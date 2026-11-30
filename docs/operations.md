# Operations runbook

## First-time setup

1. Create a source connection in the console (Developer Tools, Settings, Connections) and wait for `Available`.
2. Create one state bucket per environment, named `<project>-<env>-tfstate-<account>` as in `environments/<env>/root.hcl`. Versioning on, encryption on, public access blocked.
3. Set your account ID in `environments/<env>/account.hcl`.
4. Deploy the pipeline:
   ```bash
   cd infra/pipeline
   cp terraform.tfvars.example terraform.tfvars   # connection, repository, environments
   terraform init && terraform apply
   ```
5. The first execution runs with `bootstrap = true` and plans every unit. Approve it.
6. When an environment's first `CommitBaseline` has succeeded, set its `bootstrap = false` and `terraform apply` again.

## Everyday flow

| You do | The pipeline does |
|---|---|
| Merge to `main` | Starts an execution. QUEUED mode orders executions by arrival. |
| Check the `Approve` message | It shows unit count, whether an apply is needed, and the manifest hash. The plan output is in the Plan build log and in `plan.txt` of the Plan artifact. |
| Approve | Apply runs the saved plans. |
| `ApproveDestroy` | Shown on every run. If it says `Destroy required: false`, approving changes nothing. If `true`, read `destroy-plan.txt` first. |
| Nothing | `CommitBaseline` records the commit as the environment's new baseline. The next environment starts. |

Docs-only or CI-only commits still run: Resolve selects zero units and the approval only advances the baseline.

## Recovering from failures

| Symptom | Cause | Action |
|---|---|---|
| Apply failed (provider error, permission, quota) | Some units may be applied, others not | Fix the cause, then **Retry stage → all actions**. Resolve and Plan rerun against the same baseline; applied units show "No changes". Do not retry only the Apply action: its saved plans are stale. |
| `ERROR: the plan expired at …` | Approval took longer than `MAX_PLAN_AGE_HOURS` | Retry the stage (all actions) |
| `ERROR: … hash differs from the one Plan reported` | Artifacts changed between Plan and Apply | Treat as a security event. Find out who wrote to the artifact bucket. Then retry the stage. |
| Approval rejected | Intentional | Nothing. The next run includes the change again. Revert it on `main` if it should never deploy. |
| `ERROR: … looks renamed to …` | A unit directory was renamed | Migrate state (`terraform state mv`, or copy the state object to the new key), then set `ACK_RENAMED_UNITS=<old path>` on Resolve for one run |
| `ERROR: removed unit … is still referenced by …` | A unit was deleted while others still depend on it | Remove the dependency first, or in the same change |
| `ERROR: … depends on newly added unit(s) …` | A new unit reads outputs of another new unit | Merge the upstream unit first, the dependent second |
| `ERROR: files under … that no rule maps to a unit` | A file nothing reads was added to an environment | Move or delete it, or wire it into a unit |
| `ERROR: no successful CommitBaseline found …` | First run, or history older than 12 months, or the pipeline was recreated | `BOOTSTRAP=true` for one run, or `BASELINE_OVERRIDE=<deployed sha>` |
| `ERROR: … abandoned an Apply …` | An earlier Apply was stopped mid-run | Inspect the environment, then `ACK_PARTIAL_APPLY=true` for one run |
| State lock held | A build was killed during plan or apply | Confirm nothing runs, then `terraform force-unlock` in that unit |

## Removing infrastructure

1. Delete the unit directory and merge.
2. Resolve lists it as `REMOVED … (destroy-candidate)`. Plan creates a destroy plan from the deployed (baseline) configuration.
3. Approve `Approve` (nothing else changes), read `destroy-plan.txt`, approve `ApproveDestroy`.
4. Units are destroyed one at a time, dependents first.

An environment cannot be emptied completely through the pipeline (an empty unit inventory is treated as an error). Destroy the last unit manually or delete the environment's stage.

## Adding an environment

1. Copy `environments/stage` to `environments/<new>`, set `env.hcl` and `account.hcl`, create its state bucket.
2. Add an entry to `environments` in `infra/pipeline/terraform.tfvars` with `bootstrap = true`, and apply.
3. After its first successful `CommitBaseline`, set `bootstrap = false` and apply again.

## Optional Resolve switches

Set them as action variables on that stage's Resolve action for one run, then remove them.

| Variable | Use |
|---|---|
| `BOOTSTRAP=true` | First run of an environment |
| `BASELINE_OVERRIDE=<sha>` | Repair a lost or wrong baseline |
| `FULL_MODE=true` | Plan every unit even though a baseline exists |
| `ACK_RENAMED_UNITS=<path,...>` | Accept a rename after the state was migrated |
| `ACK_PARTIAL_APPLY=true` | Continue after an abandoned Apply was inspected |
| `NATIVE_CROSSCHECK=off` | Disable the native Terragrunt cross-check |
| `IMPLICIT_DEPS_FILE` | JSON that maps changed-file patterns to extra units (relationships Terragrunt cannot see) |

## Decommissioning

1. Remove the units through the pipeline (above), except the last unit per environment.
2. `terraform destroy` in `infra/pipeline`.
3. Destroy the remaining units with `terragrunt destroy`, then delete the state buckets.
4. Delete the source connection.
