# Test report

All tests ran against a real AWS CodePipeline in a sandbox account (`ap-south-1`), source on GitHub, two environments (named `poc-dev` / `poc-stage` during testing, stages `PocDev` / `PocStage`), Terraform 1.17.2, Terragrunt 1.2.3, CodeBuild image Amazon Linux 2023 standard 5.0. Approvals were given through the console and the CLI. Each test was a commit to `main`; the commit history of this repository shows the test commits (`test1:` … `test12:`).

The test resources were destroyed afterwards (see [Cleanup](#cleanup)).

## Summary

| # | Scenario | Result |
|---|---|---|
| 1 | Bootstrap both environments | Passed |
| 2 | Full clone through a GitHub connection | Passed |
| 3 | CI-only change | Passed |
| 4 | One unit changed in one environment | Passed |
| 5 | Comment-only change in a shared module | Passed |
| 6 | Approval rejected, then an unrelated commit | Passed |
| 7 | Unit renamed | Passed (blocked) |
| 8 | Unit added that reads another unit's outputs | Passed |
| 9 | Plan older than its expiry | Passed (blocked, then recovered) |
| 10 | Two new units, one reading the other, in one commit | Passed (blocked, then split) |
| 11 | New S3 and SQS modules and units | Passed |
| 12 | Plan artifact tampered between Plan and Apply | Passed (blocked) |
| 13 | Partial apply and Retry stage | Passed |
| 14 | Three executions in quick succession (QUEUED) | Passed |
| 15 | Delete a unit (destroy with separate approval) | Passed |
| 16 | Unmapped file under an environment | Passed (blocked) |
| 17 | Delete several units with dependencies, both environments | Passed |
| 18 | Destroy gate with nothing to destroy | Passed |

## Details

**1. Bootstrap.** `BOOTSTRAP=true` on both Resolve actions. Every unit planned, approved and applied in each environment. `CommitBaseline` succeeded, which made that commit the baseline. Bootstrap was then switched off.

**2. Full clone.** The Source action with `CODEBUILD_CLONE_REF` over a GitHub connection delivered a full Git history to CodeBuild, which Resolve needs for the baseline diff.

**3. CI-only change.** Resolve: `Mode: incremental`, baseline read from CodePipeline history, `Units selected: 0`. The approval only advanced the baseline.

**4. One unit, one environment.** Changed `max_image_count` of `ecr-app1` in dev. Dev selected only `ecr-app1` (`changed …/ecr-app1/config.hcl`); stage selected 0. In AWS, dev kept 6 images and stage still 5.

**5. Shared module.** A comment in `modules/ecr/main.tf`. Each environment selected every unit using the module, each plan reported "No changes", `apply_required=false`, nothing applied.

**6. Rejection.** Changed `ecr-base` in dev and rejected the approval. The stage failed, `CommitBaseline` did not run. The next commit (README only) resolved against the last good commit and re-selected the rejected change: `ecr-base`, plus `ecr-app1` as its dependent. The README was ignored.

**7. Rename.** `ecr-app1` renamed to `ecr-app1b`. Resolve failed with `unit …/ecr-app1 looks renamed to …/ecr-app1b. State is keyed by path: migrate the state, then list …/ecr-app1 in ACK_RENAMED_UNITS.` Nothing was planned and the baseline did not move.

**8. Added unit with a data dependency.** After undoing the rename, `ecr-app2` (reads `ecr-app1` outputs) was added. Resolve used the last good commit as the baseline (it skipped the failed rename run) and selected only the added unit. The plan used the real upstream outputs; no mock values.

**9. Plan expiry.** The stage run of test 8 waited at approval longer than 24 hours. Apply refused: `the plan expired at …. Retry the stage to re-plan.` A "Retry stage, all actions" re-planned and applied successfully.

**10. Two new dependent units in one commit.** `s3-assets` and `sqs-events` (reads `s3-assets` outputs) added together. Resolve failed: `…/sqs-events depends on newly added unit(s) ['…/s3-assets']. A plan cannot read outputs that do not exist yet. Split into two merges.`

**11. New modules.** Merged `s3-assets` alone, then `sqs-events`. Both deployed in both environments: two buckets (public access blocked, encryption, versioning, TLS-only policy, lifecycle) and two queues with dead-letter queues per environment.

**12. Tampering.** While dev waited at approval, the Plan artifact in S3 was replaced with one whose `plan-result.json` claimed `apply_required=false`, together with a recomputed `plan-result.sha256` (so the artifact was internally consistent). Apply refused before touching anything: `plan-result hash differs from the one Plan reported. Artifacts may have been altered or replaced.` The next run, against the unchanged baseline, re-included that change.

**13. Partial apply and recovery.** Changed `ecr-app1` and `s3-assets` in dev and denied `s3:PutLifecycleConfiguration` to the dev target role. Apply updated `ecr-app1` (8 images confirmed in AWS) and failed on `s3-assets` with `AccessDenied`. The baseline did not move. After the deny was lifted, "Retry stage, all actions" re-planned: `ecr-app1` "No changes", `s3-assets` "1 to change". Apply succeeded (lifecycle 45 days confirmed in AWS) and `CommitBaseline` advanced.

**14. QUEUED mode.** Two commits pushed four seconds apart while a third execution was still running. Three executions were in flight; they passed each stage one at a time in commit order and all succeeded.

**15. Delete a unit.** Removed `sqs-events` from dev. Resolve: `REMOVED …/sqs-events (destroy-candidate)`, 0 units to apply. Plan built the destroy plan from the baseline revision: `Plan: 0 to add, 0 to change, 4 to destroy`, `destroy_required=true`. After `ApproveDestroy`, the four dev queues were destroyed; the stage queues were untouched. Stage selected 0 removals, correct because the deletion was only in dev.

**16. Unmapped file.** Added `environments/poc-dev/shared/tags.hcl`, which no unit reads. Resolve failed: `files under environments/poc-dev that no rule maps to a unit (fail closed)`.

**17. Multi-unit destroy.** Removed every unit except `ecr-base` in both environments. Destroy order (dependents first):
- dev: `s3-assets`, `ecr-app2`, `ecr-app1`
- stage: `sqs-events`, `s3-assets`, `ecr-app2`, `ecr-app1`

**18. Empty destroy gate.** On every run without removals, `ApproveDestroy` reported `Destroy required: false` and `ApplyDestroy` succeeded without doing anything.

## Defects found and fixed during testing

| Defect | Fix |
|---|---|
| Output artifact names must be unique per pipeline; two stages could not both use `ManifestOutput` / `PlanOutput` | Artifact names are per stage and passed in `MANIFEST_ARTIFACT_NAME` / `PLAN_ARTIFACT_NAME` |
| Plan failed with exit status 127 after a successful `terraform plan`: a shell function defined in `pre_build` does not exist in `build` (CodeBuild keeps exported variables between phases, not functions) | Helper functions are defined in the phase that uses them |
| `ApplyDestroy` failed when there was nothing to destroy | Destroy mode succeeds as a no-op |
| One bootstrap switch for all stages would break the first stage once the second bootstrapped | Bootstrap is set per environment |
| Path normalization for files outside the working directory (design phase) broke module and cross-environment detection | Fixed before the pipeline was built |
| Deleting a unit with remaining dependents was not caught (design phase): Terragrunt silently drops a missing dependency | Checked against the baseline graph and the dependent's HCL |

## Findings that shaped the design

- Native `terragrunt find --filter '[base...source]'` missed non-`.tf` module files and files read in `inputs`, reported renames as add plus delete, and was not scoped to one environment.
- CodePipeline history is a workable baseline store, with the limits listed in [architecture.md](architecture.md#known-limitations).
- The sandbox's organization SCP denies `iam:DeleteRole` and `iam:DeleteRolePolicy` to the operator role; the IAM roles had to be disabled (deny-all) instead of deleted and are left for an administrator.

## Not tested

- `BASELINE_OVERRIDE`, `FULL_MODE`, `ACK_RENAMED_UNITS` after a real state migration, and the abandoned-Apply guard (`ACK_PARTIAL_APPLY`).
- Cross-account target roles (all environments ran in one account).
- `infra/pipeline` Terraform: written after the tests to replace the setup scripts used during testing; it is formatted and validated (`terraform validate`), but not yet applied.

## Cleanup

Destroyed after testing: the pipeline, the four CodeBuild projects and their log groups, the artifact and state buckets (all versions), every ECR repository, bucket and queue created by the pipeline, and the connection. The six IAM roles could not be deleted (organization SCP); their policies were replaced with an explicit deny-all and they are tagged `Status=decommissioned-delete-me`.
