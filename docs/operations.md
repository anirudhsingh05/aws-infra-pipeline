# Operations runbook

## First-time setup

1. Create a source connection in the console (Developer Tools, Settings, Connections) and wait for `Available`.
2. Create one state bucket per environment, named `<project>-<env>-tfstate-<account>` as in `environments/<env>/root.hcl`. Versioning on, encryption on, public access blocked.
3. Set your account ID in `environments/<env>/account.hcl`.
4. Deploy the pipelines:
   ```bash
   cd infra/pipeline
   cp terraform.tfvars.example terraform.tfvars   # connection, repository, environments
   terraform init && terraform apply
   ```
5. Each environment's first execution runs with `bootstrap = true` and plans every unit. Approve it.
6. When an environment's first Apply has succeeded, set its `bootstrap = false` and `terraform apply` again.

## Everyday flow

| You do | The pipeline does |
|---|---|
| Merge to `main` | Starts the pipeline of every environment whose files (or a shared module) changed. QUEUED mode orders executions by arrival. |
| Read the Approval message | It shows units planned, removed units, `DESTROY=true/false`, mode and baseline. The plan is in the Plan build log and in `plan.txt` / `destroy-plan.txt` of the Plan artifact. |
| Approve | Apply runs the saved plans, then the destroys. Its success is the new baseline. |

A commit that touches nothing the pipeline watches does not start it. A run that selects zero units still needs the approval; approving only advances the baseline.

## Recovering from failures

| Symptom | Cause | Action |
|---|---|---|
| Apply failed (provider error, permission, quota) | Some units may be applied, others not | Fix the cause, then **Release change** (or retry the whole pipeline). Plan re-runs against the same baseline; applied units show "No changes". Do not retry only the Apply stage: its saved plans are stale. |
| `ERROR: the plan expired at …` | Approval took longer than `MAX_PLAN_AGE_HOURS` | Release the change again |
| `ERROR: the baseline moved while this execution ran` | Another execution applied while this one waited | Release the change again |
| `ERROR: … hash differs from the one Plan reported` | Artifacts changed between Plan and Apply | Treat as a security event. Find out who wrote to the artifact bucket. Then release the change again. |
| Approval rejected | Intentional | Nothing. The next run includes the change again. Revert it on `main` if it should never deploy. |
| `ERROR: … looks renamed to …` | A unit directory was renamed | Migrate state (`terraform state mv`, or copy the state object to the new key), then set `ACK_RENAMED_UNITS=<old path>` for one run |
| `ERROR: removed unit … is still referenced by …` | A unit was deleted while others still depend on it | Remove the dependency first, or in the same change |
| `ERROR: … depends on newly added unit(s) …` | A new unit reads outputs of another new unit | Merge the upstream unit first, the dependent second |
| `ERROR: files under … that no rule maps to a unit` | A file nothing reads was added to an environment | Move or delete it, wire it into a unit, or add an implicit rule |
| `ERROR: no completed deployment of … found` | First run, history older than 12 months, or the pipeline was recreated | `BOOTSTRAP=true` for one run, or `BASELINE_OVERRIDE=<deployed sha>` |
| `ERROR: … abandoned … an apply …` | An earlier Apply was stopped mid-run | Inspect the environment, then `ACK_PARTIAL_APPLY=true` for one run |
| `ERROR: PIPELINE_EXECUTION_ID is required` (or another variable) | The pipeline definition lacks the action variables | Re-apply `infra/pipeline`, or add them as listed in [ci/scripts/README.md](../ci/scripts/README.md#pipeline-configuration) |
| State lock held | A build was killed during plan or apply | Confirm nothing runs, then `terraform force-unlock` in that unit |

## Removing infrastructure

1. Delete the unit directory and merge.
2. Plan lists it as `REMOVED … (destroy-candidate)` and creates a destroy plan from the deployed (baseline) configuration.
3. The Approval message shows `DESTROY=true`. Read `destroy-plan.txt`, then approve.
4. Apply applies any other changes, then destroys the removed units one at a time, dependents first.

An environment cannot be emptied completely through the pipeline (an empty unit inventory is treated as an error). Destroy the last unit manually or remove the environment's pipeline.

## Adding an environment

1. Copy `environments/stage` to `environments/<new>`, set `env.hcl` and `account.hcl`, create its state bucket.
2. Add an entry to `environments` in `infra/pipeline/terraform.tfvars` with `bootstrap = true`, and apply.
3. After its first successful Apply, set `bootstrap = false` and apply again.

## One-off switches

Set them for one run through `plan_variables` of the environment in `terraform.tfvars` (or on the Plan action in the console), then remove them.

| Variable | Use |
|---|---|
| `BOOTSTRAP=true` | First run of an environment (`bootstrap = true` sets it) |
| `BASELINE_OVERRIDE=<sha>` | Repair a lost or wrong baseline |
| `FULL_MODE=true` | Plan every unit even though a baseline exists |
| `ACK_RENAMED_UNITS=<path,...>` | Accept a rename after the state was migrated |
| `ACK_PARTIAL_APPLY=true` | Continue after an abandoned Apply was inspected |
| `NATIVE_CROSSCHECK=off` | Disable the native Terragrunt cross-check |

The full list is in [ci/scripts/README.md](../ci/scripts/README.md#optional-switches-set-on-the-plan-action-for-one-run-then-remove).

## Decommissioning

1. Remove the units through the pipelines (above), except the last unit per environment.
2. `terraform destroy` in `infra/pipeline`.
3. Destroy the remaining units with `terragrunt destroy`, then delete the state buckets.
4. Delete the source connection.
