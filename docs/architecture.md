# Architecture

## Goal

Deploy only what changed. A merge to `main` is promoted environment by environment. In each environment the pipeline plans the Terragrunt units affected since the last successful deployment there, waits for a human, applies exactly the saved plans, and then records that the environment is at this commit.

## Separation of concerns

| Layer | Responsibility |
|---|---|
| Terraform | Resources (modules under `modules/`) |
| Terragrunt | Units, dependency graph, state per unit, run order |
| CodePipeline | Ordering of environments, approvals, the record of what was deployed |
| CodeBuild buildspecs | Change detection, planning, verification, applying |

## Pipeline

```mermaid
flowchart LR
  SRC["Source<br/>GitHub main, full clone"] --> DEV
  subgraph DEV["Stage: Dev"]
    direction LR
    R1[Resolve] --> P1[Plan] --> A1{{Approve}} --> X1[Apply] --> D1{{ApproveDestroy}} --> Y1[ApplyDestroy] --> C1[CommitBaseline]
  end
  DEV --> STG["Stage: Stage<br/>(same seven actions)"]
```

- Pipeline type **V2**, execution mode **QUEUED**: executions run one at a time per stage, in arrival order.
- A stage is locked while an execution is inside it, so one environment never runs two deployments at once.
- Each stage has its own Terraform state, target role, approvals and baseline.

## The baseline

**Definition.** The baseline of an environment is the source commit of the most recent pipeline execution whose `CommitBaseline` action, in that environment's stage, succeeded.

Resolve reads it from CodePipeline itself:

```mermaid
sequenceDiagram
  participant R as Resolve
  participant CP as CodePipeline API
  participant G as Git (full clone)
  R->>CP: list-action-executions (this pipeline)
  CP-->>R: action history (12 months)
  R->>R: newest Succeeded CommitBaseline in this stage, not this execution
  R->>CP: get-pipeline-execution (that execution)
  CP-->>R: source revision = baseline commit
  R->>G: commit exists? ancestor of source commit?
  R->>G: git diff --name-status -M baseline..source
```

Nothing is written to SSM, DynamoDB, tags or files. `CommitBaseline` is the last action of the stage and only succeeds when everything before it succeeded for the same plan, so its success is the record.

| Situation | Behavior |
|---|---|
| No successful `CommitBaseline` yet | Resolve fails. `BOOTSTRAP=true` selects every unit, once. |
| `BOOTSTRAP=true` although history exists | Resolve fails (prevents silent full redeploys) |
| Baseline must be repaired | `BASELINE_OVERRIDE=<sha>`, recorded in the manifest |
| Baseline not an ancestor of the source | Resolve fails (rollback or rewritten history) |
| An earlier Apply was abandoned | Resolve fails until `ACK_PARTIAL_APPLY=true` |
| Rejected approval or failed action | No `CommitBaseline`, so the baseline stays and the next run includes the change again |

## Change detection

Hybrid: Git says which files changed, Terragrunt says which units exist, how they depend on each other and which files each one reads (`terragrunt find --json --dependencies --reading`), and a small rule set covers what Terragrunt cannot see.

| Changed file | Selected units |
|---|---|
| `<unit>/terragrunt.hcl` or any file in a unit's `reading` list (`config.hcl`, `env.hcl`, `root.hcl`, module `.tf`) | Every unit that reads it |
| Any file under a module directory a unit uses (not only `.tf`) | Every unit using the module |
| A file inside a unit directory that nothing reads (`functions/*.js`, `policy/*.json`) | The enclosing unit |
| Documentation, CI files | None (recorded as ignored) |
| A file under the environment that no rule maps | **Run fails** |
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
  R[Resolve] -- manifest.json + sha256 --> P[Plan]
  P -- "saved plans, plan-result.json, checksums (S3 artifact)" --> X[Apply]
  P -- "MANIFEST_SHA256, PLAN_RESULT_SHA256 (pipeline variables)" --> X
  X --> C[CommitBaseline]
```

- **One decision point.** Only Resolve decides what to deploy. Plan and Apply never recalculate it.
- **Exact units.** Plan and Apply use one exact-path `--filter` per unit; no graph expansion.
- **Saved plans only.** Apply applies the native plan files Plan saved (`--out-dir`), and only those whose plan has changes.
- **Independent hash channel.** Plan exports the manifest and plan-result hashes as CodePipeline variables. Apply and CommitBaseline compare them with the artifacts. CodePipeline holds the variables outside the artifact bucket, so replacing artifacts in S3 is detected.
- **Other checks before Apply touches anything:** artifact checksums, per-plan-file checksums, plan files equal manifest units, source fingerprint (identical working copy), plan expiry (24 h default), account ID after assuming the role.
- **No mocks in plans.** A `mock-` value in a plan fails the Plan step.

## Deleted and renamed units

- A unit removed from the repository becomes a **destroy candidate**. Plan creates a `plan -destroy` from a worktree of the **baseline** revision (the configuration that is actually deployed).
- Destroys need the separate `ApproveDestroy` gate, then run one unit at a time, **dependents first**, from the saved destroy plans.
- A **rename** is blocked: state is keyed by path, so a rename would mean an empty new state and a destroy of the old resources. Migrate the state, then list the old path in `ACK_RENAMED_UNITS`.
- A removed unit that another unit still references is blocked.
- With nothing to destroy, `ApproveDestroy` shows that in its message and `ApplyDestroy` is a no-op.

## Security

| Principal | Can |
|---|---|
| Resolve, CommitBaseline (`cb-meta`) | Read this pipeline's history, clone the repository. No target-account access. |
| Plan (`cb-plan`) | Assume the environment target roles |
| Apply (`cb-apply`) | Assume the environment target roles, read pipeline history |
| Target role (per environment) | Manage only that environment's resources (name prefixes) and its state bucket |
| CodePipeline role | Start the four builds, use the connection, read and write artifacts |

The artifact bucket holds saved plans, which can contain secret values: it is private, encrypted, TLS-only and expires objects. Human-readable plan summaries are redacted on a best-effort basis.

## Known limitations

- The baseline depends on CodePipeline history (12 months). Recreating the pipeline or renaming a stage or action erases it.
- A new unit that reads another new unit's outputs needs two merges.
- A downstream unit is planned with the upstream's currently applied outputs. If an upstream apply changes an output, the downstream is not reselected automatically.
- An environment with zero units fails Resolve (empty inventory is treated as an error).
- Assumed-role sessions are limited to one hour (role chaining).
