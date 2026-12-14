# Architecture

## Goal

Deploy only what changed. Each environment has its own pipeline. A merge that touches the environment (or a shared module) starts it; the pipeline plans the Terragrunt units affected since the last successful deployment of that environment, waits for a human, and applies exactly the saved plans. The successful Apply is the record that the environment is at this commit.

## Separation of concerns

| Layer | Responsibility |
|---|---|
| Terraform | Resources (modules under `modules/`) |
| Terragrunt | Units, dependency graph, state per unit, run order |
| CodePipeline | Triggers, approvals, the record of what was deployed |
| `ci/scripts` (run by the buildspecs) | Change detection, planning, verification, applying |

## Pipelines

```mermaid
flowchart LR
  G["GitHub main"] -- "environments/dev/** or modules/**" --> D
  G -- "environments/stage/** or modules/**" --> S
  subgraph D["infra-dev"]
    direction LR
    DS[Source] --> DP[Plan] --> DA{{Approval}} --> DX[Apply]
  end
  subgraph S["infra-stage"]
    direction LR
    SS[Source] --> SP[Plan] --> SA{{Approval}} --> SX[Apply]
  end
```

- Pipeline type **V2**, execution mode **QUEUED** by default: executions of one pipeline run one at a time, in arrival order.
- Each pipeline has its own CodeBuild projects, IAM roles, target role, Terraform state and baseline.
- Push triggers filter on file paths, so a commit that only touches another environment does not start this pipeline.

| Stage | Action | Does |
|---|---|---|
| Source | `Source` (namespace `SourceVariables`) | Full clone of the commit (the baseline diff needs Git history) |
| Plan | `Plan` (namespace `PlanVars`) | `resolve.sh` (CodeBuild role only), then `plan.sh` (target role) |
| Approval | `Approve` | Manual approval; the message shows unit count, removed-unit count, `DESTROY`, mode and baseline |
| Apply | `Apply` | `verify.sh` (CodeBuild role only), then `apply.sh` (target role): changes first, then destroys |

## The baseline

**Definition.** The baseline of an environment is the source commit of the most recent other execution of its pipeline whose `Apply` action succeeded after a successful `Plan`.

`resolve.sh` reads it from CodePipeline itself:

```mermaid
sequenceDiagram
  participant R as resolve.sh
  participant CP as CodePipeline API
  participant G as Git (full clone)
  R->>CP: list-action-executions (this pipeline)
  CP-->>R: action history (12 months)
  R->>R: newest other execution with Apply Succeeded after its Plan
  R->>CP: get-pipeline-execution (that execution)
  CP-->>R: source revision = baseline commit
  R->>G: commit exists? ancestor of source commit?
  R->>G: git diff --name-status -M baseline..source
```

Nothing is written to SSM, DynamoDB, tags or files. Apply is the last action and only succeeds when everything before it succeeded for the same plan, so its success is the record.

| Situation | Behavior |
|---|---|
| No successful Apply in the history | Plan fails. `BOOTSTRAP=true` selects every unit, once. |
| `BOOTSTRAP=true` although history exists | Plan fails (prevents silent full redeploys) |
| Baseline must be repaired | `BASELINE_OVERRIDE=<sha>`, recorded in the manifest |
| Baseline not an ancestor of the source | Plan fails (rollback or rewritten history) |
| Another execution's Apply was abandoned after the baseline | Plan fails until `ACK_PARTIAL_APPLY=true` |
| Rejected approval or failed Apply | The baseline stays; the next run includes the change again |
| The baseline moved while this execution waited (another execution applied) | Apply fails; release the change again to re-plan |

## Change detection

Hybrid: Git says which files changed; Terragrunt says which units exist, how they depend on each other and which files each one reads (`terragrunt find --json --dependencies --reading`); a small rule set covers what Terragrunt cannot see.

| Changed file | Selected units |
|---|---|
| `<unit>/terragrunt.hcl` or any file in a unit's `reading` list (`config.hcl`, `env.hcl`, `root.hcl`, module `.tf`) | Every unit that reads it |
| A file a unit's baseline version read (for example a deleted file) | That unit |
| Any file under a module directory a unit uses (not only `.tf`) | Every unit using the module |
| A file inside a unit directory that nothing reads (`policy/*.json`) | The enclosing unit |
| Documentation and tooling (`docs/`, `.github/`, `tools/`, `ci/`, `infra/`, `*.md`) | None (recorded as ignored) |
| A file under the environment that no rule maps | **Plan fails** |
| Module used by no unit of this environment, or files of other environments | None for this environment |

Then:

1. Dependents are added transitively.
2. Added units are always selected. A selected unit that depends on a unit **added in the same commit** fails the run: its plan would need outputs that do not exist yet, and mocks are allowed only for `init` and `validate`.
3. Removed units go to the destroy flow.
4. Native `terragrunt find --filter '[base...source] | ./<env>/**'` must be a subset of the result (safety net).

Why not native Terragrunt alone: in tests, `--filter '[base...source]'` missed non-`.tf` module files and files read with `file()` inside `inputs`, reported a rename as an add plus a delete (a destroy of live resources), did not report remaining dependents of a deleted unit, and is not scoped to one environment. `--filter-affected` compares with the default branch, which is not the deployed commit.

## Plan and Apply integrity

```mermaid
flowchart LR
  R[resolve.sh] -- manifest.json + sha256 --> P[plan.sh]
  P -- "saved plans, plan-result.json, checksums (S3 artifact)" --> V[verify.sh]
  P -- "MANIFEST_SHA256, PLAN_RESULT_SHA256 (pipeline variables)" --> V
  V --> X[apply.sh]
```

- **One decision point.** Only `resolve.sh` decides what to deploy. Plan and Apply never recalculate it.
- **Exact units.** Plan and Apply use one exact-path `--filter` per unit; no graph expansion.
- **Saved plans only.** Apply applies the native plan files Plan saved (`--out-dir`), and only those whose plan has changes.
- **Independent hash channel.** Plan exports the manifest and plan-result hashes as CodePipeline variables (`PlanVars`). Apply compares them with the artifacts. CodePipeline holds the variables outside the artifact bucket, so replacing artifacts in S3 is detected.
- **Other checks before Apply touches anything:** artifact checksums, per-plan-file checksums, plan files equal manifest units, source fingerprint (identical working copy), plan expiry (24 h default), the baseline did not move, the account ID after assuming the role.
- **Fail early on a failed role switch.** If `sts:AssumeRole` fails or returns no credentials, the build stops at once instead of continuing with the CodeBuild role.
- **No mocks in plans.** A `mock-` value in a plan fails the Plan step.

## Removed and renamed units

- A unit removed from the repository becomes a **destroy candidate**. Plan creates a `plan -destroy` from a worktree of the **baseline** revision (the configuration that is actually deployed).
- The one Approval covers changes and destroys; its message shows `DESTROY=true` and the removed-unit count, and `destroy-plan.txt` is in the Plan artifact and log.
- Apply applies the changes first (a surviving unit that used a removed unit must drop that dependency before the removed unit goes), then destroys removed units one at a time, **dependents first**, from the saved destroy plans.
- A **rename** is blocked: state is keyed by path, so a rename would mean an empty new state and a destroy of the old resources. Migrate the state, then list the old path in `ACK_RENAMED_UNITS`.
- A removed unit that another unit still references is blocked.

## Security

| Principal | Can |
|---|---|
| `<env>-plan`, `<env>-apply` CodeBuild roles | Read their own pipeline's history, clone the repository, assume their own environment's target role |
| Target role (per environment) | Manage only that environment's resources (name prefixes) and its state bucket |
| CodePipeline role | Start the builds, use the connection, read and write artifacts |

`resolve.sh` and `verify.sh` run before any role switch, so deciding and checking happen without target-account access. The artifact bucket holds saved plans, which can contain secret values: it is private, encrypted, TLS-only and expires objects. Human-readable plan summaries are redacted on a best-effort basis.

## Known limitations

- The baseline depends on CodePipeline history (12 months). Recreating a pipeline or renaming the `Plan` or `Apply` action erases it (repair with `BASELINE_OVERRIDE`).
- The scripts depend on the pipeline passing the action variables and namespaces. A pipeline defined elsewhere without them fails at the first script (`PIPELINE_EXECUTION_ID is required`).
- A new unit that reads another new unit's outputs needs two merges.
- A downstream unit is planned with the upstream's currently applied outputs. If an upstream apply changes an output, the downstream is not reselected automatically.
- An environment with zero units fails the Plan (empty inventory is treated as an error).
- Assumed-role sessions are limited to one hour (role chaining).
- Units that talk to private endpoints (for example a private EKS API) need the CodeBuild projects in a VPC that can reach them.
