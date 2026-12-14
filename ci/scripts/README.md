# `ci/scripts`: change-aware deployment logic

The CodeBuild buildspecs in `ci/buildspecs/` only call these scripts. Instead of planning and
applying every unit of an environment, a pipeline run deploys only the units affected by the
commits since that environment's **last successful deployment**, and destroys units that were
removed from the repository.

Each environment has its own pipeline with four stages:

```text
Source ──► Plan ──► Approval ──► Apply
```

| Stage | What happens |
|---|---|
| Plan | Finds the baseline, works out which units changed, plans them, and makes destroy plans for removed units. |
| Approval | One manual approval for everything. The message shows the counts, for example `3 unit(s) planned, 1 removed unit(s), DESTROY=true`. |
| Apply | Checks that the artifact is exactly what was planned, applies the changes, then destroys the removed units. Its success makes the commit the new baseline. |

## Files

| File | Runs in | Purpose |
|---|---|---|
| `common.sh` | all | Shared helpers: paths, required variables, assume-role, pipeline history, fingerprint, filters, redaction. Sourced, not run. |
| `install-tools.sh` | Plan and Apply, `install` | Installs the pinned Terraform and Terragrunt and verifies them (ELF header, SHA256SUMS). |
| `resolve.sh` | Plan, `pre_build` | Baseline, git diff, impact analysis. Writes `manifest.json`. CodeBuild role only. |
| `plan.sh` | Plan, `build` | Plans the manifest units and the destroy plans with the target role. Writes `plan-result.json`. |
| `verify.sh` | Apply, `pre_build` | Every check before anything changes. CodeBuild role only. |
| `apply.sh` | Apply, `build` | Applies the verified plans, then the destroys, with the target role. |

The scripts embed small Python blocks (`python3 - <<'PY'`) for the parts that are awkward in
bash: timestamp handling, graph sorting, path normalization. `python3` ships with the CodeBuild
standard images.

## How the baseline is found

Nothing is stored in SSM, DynamoDB or S3. The baseline is the source commit of the most recent
**other** execution of this pipeline whose Apply succeeded after a successful Plan, read from
CodePipeline's execution history (`list-action-executions`).

- A rejected approval or a failed Apply never becomes the baseline. The next run plans those
  changes again.
- An Apply of another execution that was **Abandoned** (stopped) or is still **InProgress** after
  the baseline stops the Plan, because the infrastructure may be partly changed. Inspect it, then
  run once with `ACK_PARTIAL_APPLY=true`. A plain **Failed** Apply does not block.

| Mode | When | Units planned |
|---|---|---|
| `incremental` | baseline found, baseline ≠ source | affected units only |
| `noop` | baseline = source | none |
| `full` | `FULL_MODE=true` | all units |
| `bootstrap` | no baseline in history and `BOOTSTRAP=true` | all units |

## How changed files map to units

`git diff --name-status -M <baseline> <source>` lists the changed files. Terragrunt
(`terragrunt find --json --dependencies --reading`) lists every unit, its dependencies and every
file it reads. Each changed file is then matched, in this order:

1. The file is a unit's `terragrunt.hcl` or a file the unit reads (`env.hcl`, `root.hcl`,
   `config.hcl`, `read_terragrunt_config`, `file()`, module sources).
2. The baseline version of a unit read the file (for example a deleted file).
3. The file belongs to a removed unit: it is handled by the destroy logic.
4. Documentation and tooling (`.md`, `.txt`, images, `docs/`, `.github/`, `tools/`, `ci/`,
   `infra/`): ignored.
5. The file is inside a module folder a unit uses (`modules/<name>/...`), including non-`.tf` files.
6. The file is inside a unit's folder.
7. A rule in `ci/implicit-dependencies.json` (optional, see below).

Every unit that depends on a selected unit, directly or indirectly, is added too. Units are
planned in dependency order.

Terragrunt's own change filter (`--filter '[baseline...source]'`) runs as a cross-check. If it
selects a unit the analysis did not, the Plan fails.

### The Plan fails on purpose when

| Message contains | Meaning and fix |
|---|---|
| `no rule maps to a unit (fail closed)` | A file under the environment matches no unit. Move it into a unit, or add an implicit rule. |
| `is still referenced by` | A removed unit is still a dependency of another unit. Remove the dependency first. |
| `looks renamed to` | A unit folder was renamed. State is keyed by path: migrate the state, then set `ACK_RENAMED_UNITS=<old path>`. |
| `depends on newly added unit(s)` | A new unit and a unit that reads its outputs are in the same merge. Merge the new unit first. |
| `is not an ancestor` | The commit being deployed does not contain the baseline (rollback or rewritten history). Use `BASELINE_OVERRIDE` if this is intended. |
| `native Terragrunt selected units` | The cross-check found a unit the analysis missed. Report it; `NATIVE_CROSSCHECK=off` only as a last resort. |
| `a 'mock-' value appears in a plan` | A dependency was never applied, so its mock output reached a plan. |
| `PIPELINE_EXECUTION_ID is required` (or another variable) | The pipeline action does not pass the variable. See [Pipeline configuration](#pipeline-configuration). |

## What Apply checks before changing anything

- **Checksums:** the manifest, plan result and plan tarballs match their checksums.
- **Pipeline variables:** the manifest and plan-result hashes equal the ones Plan exported as
  pipeline variables, a channel outside the artifact bucket.
- **Environment and execution:** the artifact belongs to this environment and this execution.
- **Plan age:** the plan is younger than `MAX_PLAN_AGE_HOURS` (default 24).
- **Same source:** the checkout is the planned commit with the same file contents (fingerprint).
- **Plan files:** every plan file matches its recorded checksum, and the plan files are exactly the
  manifest units.
- **Baseline:** it did not move since Plan, and the deployed commit descends from it, so the
  baseline never moves backwards. With `BASELINE_OVERRIDE`, both checks use the override commit.

Then Apply applies the changed units (current commit), then destroys removed units one at a time,
dependents first, from the **baseline** commit (the removed units only exist there).

## Pipeline configuration

`infra/pipeline` sets all of this. It is listed here because the scripts depend on it: a
pipeline that runs the buildspecs without these settings fails at the first script.

CodeBuild project variables: `ENV_PATH`, `TERRAFORM_VERSION`, `TERRAGRUNT_VERSION`,
`TARGET_ROLE_ARN`, `TARGET_ACCOUNT_ID`.

| Action | Namespace | Environment variables |
|---|---|---|
| Source | `SourceVariables` | none |
| Plan | `PlanVars` | `PIPELINE_NAME`, `PIPELINE_EXECUTION_ID=#{codepipeline.PipelineExecutionId}`, `SOURCE_COMMIT=#{SourceVariables.CommitId}` |
| Apply | none | `PIPELINE_NAME`, `PIPELINE_EXECUTION_ID`, `EXPECTED_MANIFEST_SHA256=#{PlanVars.MANIFEST_SHA256}`, `EXPECTED_PLAN_RESULT_SHA256=#{PlanVars.PLAN_RESULT_SHA256}`, `PLAN_ARTIFACT_NAME=PlanOutput` |

Plan exports: `RESOLVE_MODE`, `UNIT_COUNT`, `ADDED_COUNT`, `DESTROY_COUNT`, `BASELINE_COMMIT`,
`MANIFEST_SHA256`, `PLAN_RESULT_SHA256`, `APPLY_REQUIRED`, `DESTROY_REQUIRED`.

IAM: both CodeBuild roles need `codepipeline:ListActionExecutions` and
`codepipeline:GetPipelineExecution` on their own pipeline, and `sts:AssumeRole` on the target role.

### Optional switches (set on the Plan action for one run, then remove)

| Variable | Effect |
|---|---|
| `BASELINE_OVERRIDE=<40-hex commit>` | Use this commit as the baseline instead of the history (repair). Recorded in the manifest. |
| `FULL_MODE=true` | Plan all units although a baseline exists (drift check). |
| `BOOTSTRAP=true` | First deployment of an environment with no history. Refused once a baseline exists. |
| `ACK_PARTIAL_APPLY=true` | Continue after an abandoned Apply was inspected. |
| `ACK_RENAMED_UNITS=<path>,<path>` | Removed unit paths whose state was migrated (not destroyed). |
| `NATIVE_CROSSCHECK=off` | Skip the Terragrunt cross-check. |
| `MAX_PLAN_AGE_HOURS` | Plan lifetime, default 24. |
| `TG_PARALLELISM` | Units run at once, default 4. |
| `TG_RUN_EXTRA_ARGS` | Extra flags for `terragrunt run --all`. |
| `TOOLS_MIRROR_S3` | S3 prefix with `terragrunt/v<version>/terragrunt_linux_amd64` and `SHA256SUMS`. |
| `RECORDS_BUCKET`, `RECORDS_KMS_KEY` | On Apply: audit copy of what was approved, per execution. |

### Implicit dependencies

For links Terragrunt cannot see, create `ci/implicit-dependencies.json`:

```json
[
  { "pattern": "environments/dev/ap-south-1/shared/*.json",
    "units": ["environments/dev/ap-south-1/s3-assets", "environments/dev/ap-south-1/sqs-events"] }
]
```

## Artifacts (PlanOutput)

`manifest.json` (why each unit was selected), `plan-result.json` (per-unit result and plan
checksums), `plan.txt` and `destroy-plan.txt` (readable plans, secrets masked), the plan tarballs,
and their checksums.

## Running resolve locally

`resolve.sh` needs no AWS access when the baseline is given explicitly, which makes it easy to
check what a change would select:

```bash
CODEBUILD_SRC_DIR=$PWD CI_TMP=/tmp/ci ENV_PATH=environments/dev \
SOURCE_COMMIT=$(git rev-parse HEAD) BASELINE_OVERRIDE=$(git rev-parse HEAD~1) \
PIPELINE_EXECUTION_ID=local bash ci/scripts/resolve.sh
cat plan-output/manifest.json
```

## Known limits

- One pipeline per environment: actions are matched by name, not by stage.
- CodePipeline keeps 12 months of history. Recreating the pipeline, or renaming the Plan or Apply
  action, loses the baseline: run once with `BASELINE_OVERRIDE`.
- A plan older than `MAX_PLAN_AGE_HOURS` must be re-planned: release the change again.
- An environment with zero units fails the Plan (an empty inventory is treated as an error).
