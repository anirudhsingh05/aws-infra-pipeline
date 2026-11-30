# Change-aware Terragrunt delivery pipeline on AWS

[![ci](https://github.com/anirudhsingh05/aws-infra-pipeline/actions/workflows/ci.yml/badge.svg)](https://github.com/anirudhsingh05/aws-infra-pipeline/actions/workflows/ci.yml)

An AWS CodePipeline that deploys **only the Terragrunt units that changed**, promotes them environment by environment, and requires a human approval before every apply and, separately, before every destroy.

- **Selective.** A change to one unit plans that unit and its dependents, nothing else.
- **Per-environment baseline, no extra store.** "Last deployed commit" is read from CodePipeline's own execution history. No SSM parameter, no DynamoDB table.
- **Plan once, apply exactly that.** Apply runs the saved plans, verified against hashes kept outside the artifact bucket.
- **Fail closed.** Unknown files, renames, broken dependencies, stale plans and tampered artifacts stop the pipeline instead of being skipped.
- **Explicit destroys.** Removing a unit produces a destroy plan from the deployed configuration and a separate approval.

Tested end to end on AWS: 18 scenarios, see the [test report](docs/test-report.md).

## How it works

```mermaid
flowchart LR
  SRC["GitHub main<br/>(full clone)"] --> DEV
  subgraph DEV["Dev"]
    direction LR
    R1[Resolve] --> P1[Plan] --> A1{{Approve}} --> X1[Apply] --> D1{{Approve destroy}} --> Y1[Apply destroy] --> C1[Commit baseline]
  end
  DEV --> STG["Stage<br/>(same steps)"]
```

| Step | What it does |
|---|---|
| **Resolve** | Finds the environment's last deployed commit in the pipeline history, diffs it with the new commit, maps changed files to Terragrunt units (plus dependents), and writes a hashed manifest. |
| **Plan** | Plans exactly the manifest units and saves the native plan files; builds destroy plans for removed units from the deployed revision. |
| **Approve** | A person reviews the plan. |
| **Apply** | Verifies hashes, checksums, source fingerprint and plan age, then applies only the saved plans that have changes. |
| **Approve destroy / Apply destroy** | Separate gate for destroys; dependents first. A no-op when nothing is removed. |
| **Commit baseline** | Verifies that every earlier step succeeded for this plan. Its success *is* the new baseline. |

Details: [docs/architecture.md](docs/architecture.md).

## Repository layout

```text
.
â”œâ”€â”€ ci/buildspecs/            CodeBuild buildspecs: resolve, plan, apply, commit-baseline
â”œâ”€â”€ environments/
â”‚   â”œâ”€â”€ dev/                  root.hcl (state per environment), env.hcl, account.hcl
â”‚   â”‚   â””â”€â”€ ap-south-1/       units: ecr-base, ecr-app1, ecr-app2, s3-assets, sqs-events
â”‚   â””â”€â”€ stage/
â”œâ”€â”€ infra/pipeline/           Terraform for the pipeline, CodeBuild projects, IAM, artifact bucket
â”œâ”€â”€ modules/                  Terraform modules: ecr, s3, sqs
â”œâ”€â”€ docs/                     architecture, operations runbook, test report
â””â”€â”€ tools/                    static checks used by CI
```

Unit graph (each environment):

```mermaid
flowchart LR
  base[ecr-base] --> app1[ecr-app1] --> app2[ecr-app2]
  s3[s3-assets] --> sqs[sqs-events]
```

## Getting started

Prerequisites: an AWS account, a GitHub repository, Terraform >= 1.12 and Terragrunt 1.x locally.

1. **Connection.** In the AWS console: Developer Tools â†’ Settings â†’ Connections â†’ Create connection (GitHub), and authorize it.
2. **State buckets.** One per environment: `infra-<env>-tfstate-<account>` (versioned, encrypted, private).
3. **Account ID.** Set it in `environments/<env>/account.hcl`.
4. **Pipeline.**
   ```bash
   cd infra/pipeline
   cp terraform.tfvars.example terraform.tfvars   # connection ARN, repository, environments
   terraform init && terraform apply
   ```
5. **First run.** Environments start with `bootstrap = true` (every unit planned). After the first successful run per environment set it to `false` and apply again.

Day-to-day use, recovery from failures and decommissioning: [docs/operations.md](docs/operations.md).

## Local checks

```bash
make fmt        # terraform fmt + terragrunt hcl fmt
make validate   # terraform validate on every module and infra/pipeline
make lint       # yamllint + buildspec bash/python syntax
```

The same checks run in GitHub Actions on every pull request.

## Tech stack

AWS CodePipeline (V2, QUEUED) Â· AWS CodeBuild Â· AWS CodeConnections Â· Terraform 1.17 Â· Terragrunt 1.2 Â· Amazon S3 Â· Amazon ECR Â· Amazon SQS Â· IAM

## Status and limitations

A proof of concept that has been exercised on AWS, not a hardened product. Known limits (12-month pipeline history as the baseline store, two merges for new dependent units, output staleness of downstream units, one-hour role sessions) are listed in [docs/architecture.md](docs/architecture.md#known-limitations).
