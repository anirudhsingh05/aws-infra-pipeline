# Change-aware Terragrunt delivery pipeline on AWS

[![ci](https://github.com/anirudhsingh05/aws-infra-pipeline/actions/workflows/ci.yml/badge.svg)](https://github.com/anirudhsingh05/aws-infra-pipeline/actions/workflows/ci.yml)

AWS CodePipeline pipelines that deploy **only the Terragrunt units that changed** since an environment's last successful deployment, behind a human approval, and that clean up units removed from the repository.

- **Selective.** A change to one unit plans that unit and its dependents, nothing else. A change to a shared module plans every unit that uses it.
- **Per-environment baseline, no extra store.** "Last deployed commit" is read from CodePipeline's own execution history. No SSM parameter, no DynamoDB table.
- **Plan once, apply exactly that.** Apply runs the saved plans, verified against hashes passed outside the artifact bucket.
- **Fail closed.** Unknown files, renames, broken dependencies, stale plans and tampered artifacts stop the pipeline instead of being skipped.
- **Destroys are explicit.** A removed unit gets a destroy plan from the deployed configuration, and the approval message shows the destroy count.

Tested end to end on AWS, then run on two existing environment pipelines. See the [test report](docs/test-report.md).

## How it works

One pipeline per environment, started by commits that touch that environment or a shared module:

```mermaid
flowchart LR
  SRC["Source<br/>GitHub main, full clone"] --> P[Plan] --> A{{Approval}} --> X[Apply]
```

| Stage | What it does |
|---|---|
| **Plan** | Finds the environment's last deployed commit in the pipeline history, diffs it with the new commit, maps changed files to Terragrunt units (plus dependents), plans exactly those units and saves the native plan files. Units removed from the repository get destroy plans from the deployed revision. |
| **Approval** | A person reviews the plan. The message shows the counts, for example `2 unit(s) planned, 1 removed unit(s), DESTROY=true`. |
| **Apply** | Verifies hashes, checksums, source fingerprint and plan age, applies the saved plans that have changes, then destroys the removed units (dependents first). Its success makes the commit the environment's new baseline. |

The logic lives in shell scripts in [`ci/scripts/`](ci/scripts/README.md); the buildspecs only call them. Details: [docs/architecture.md](docs/architecture.md).

## Repository layout

```text
.
├── ci/
│   ├── buildspecs/           buildspec-plan.yaml, buildspec-apply.yaml (call the scripts)
│   └── scripts/              resolve, plan, verify, apply, install-tools, common
├── environments/
│   ├── dev/                  root.hcl (state per environment), env.hcl, account.hcl
│   │   └── ap-south-1/       units: ecr-base, ecr-app1, ecr-app2, s3-assets, sqs-events
│   └── stage/
├── infra/pipeline/           Terraform for the pipelines, CodeBuild projects, IAM, artifact bucket
├── modules/                  Terraform modules: ecr, s3, sqs
├── docs/                     architecture, operations runbook, test report
└── tools/                    static checks used by CI
```

Unit graph (each environment):

```mermaid
flowchart LR
  base[ecr-base] --> app1[ecr-app1] --> app2[ecr-app2]
  s3[s3-assets] --> sqs[sqs-events]
```

## Getting started

Prerequisites: an AWS account, a GitHub repository, Terraform >= 1.12 and Terragrunt 1.x locally.

1. **Connection.** In the AWS console: Developer Tools → Settings → Connections → Create connection (GitHub), and authorize it.
2. **State buckets.** One per environment: `infra-<env>-tfstate-<account>` (versioned, encrypted, private).
3. **Account ID.** Set it in `environments/<env>/account.hcl`.
4. **Pipelines.**
   ```bash
   cd infra/pipeline
   cp terraform.tfvars.example terraform.tfvars   # connection ARN, repository, environments
   terraform init && terraform apply
   ```
5. **First run.** Environments start with `bootstrap = true` (every unit planned). After an environment's first successful Apply, set it to `false` and apply again.

Day-to-day use, recovery from failures and decommissioning: [docs/operations.md](docs/operations.md).

## Local checks

```bash
make fmt        # terraform fmt + terragrunt hcl fmt
make validate   # terraform validate on every module and infra/pipeline
make lint       # yamllint + bash/python syntax of the buildspecs and ci/scripts
```

The same checks run in GitHub Actions on every pull request. `ci/scripts/resolve.sh` can also run locally, without AWS, to see what a change would select (see [ci/scripts/README.md](ci/scripts/README.md#running-resolve-locally)).

## Tech stack

AWS CodePipeline (V2) · AWS CodeBuild · AWS CodeConnections · Terraform 1.17 · Terragrunt 1.2 · Amazon S3 · Amazon ECR · Amazon SQS · IAM · Bash, with small embedded Python blocks

## Status and limitations

A working design that has been exercised on AWS, not a hardened product. Known limits (12-month pipeline history as the baseline store, two merges for new dependent units, output staleness of downstream units, one-hour role sessions) are listed in [docs/architecture.md](docs/architecture.md#known-limitations).
