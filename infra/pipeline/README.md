# `infra/pipeline`: the delivery pipeline as code

Terraform for everything the deployment pipeline needs:

| Resource | Purpose |
|---|---|
| `aws_codepipeline.this` | V2 pipeline, QUEUED mode, one stage per environment |
| `aws_codebuild_project.this` (4) | `resolve`, `plan`, `apply`, `commit`, each pointing at its buildspec in `ci/buildspecs/` |
| `aws_iam_role.codebuild` (3) | `meta` (Resolve, CommitBaseline), `plan`, `apply`: least privilege per step |
| `aws_iam_role.target` (per environment) | Role Plan and Apply assume; only that environment's resources and state |
| `aws_iam_role.pipeline` | CodePipeline service role |
| `aws_s3_bucket.artifacts` | Artifact store: private, encrypted, TLS only, expiring (saved plans can contain secrets) |
| `aws_cloudwatch_log_group.build` (4) | Build logs with a retention period |

## Prerequisites (one-time, outside Terraform)

1. **A source connection.** Developer Tools, Settings, Connections, Create connection (for example GitHub), install the AWS app, wait for `Available`. Connections can only be authorized in the console.
2. **A state bucket per environment**, named as in `environments/<env>/root.hcl`: `<project>-<env>-tfstate-<account>`. Versioning and encryption on, public access blocked.
3. **This module's own state.** Add a backend block (for example S3) before using it for anything that matters.

## Usage

```bash
cd infra/pipeline
cp terraform.tfvars.example terraform.tfvars   # fill in connection, repository, environments
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

First run of every environment: set `bootstrap = true` for it. After its first successful `CommitBaseline`, set it to `false` and apply again.

## Inputs

| Name | Default | Description |
|---|---|---|
| `name` | `"pipeline-poc"` | Prefix of every resource name |
| `region` | `"ap-south-1"` | Region of the pipeline |
| `connection_arn` | | CodeConnections connection ARN (must be `Available`) |
| `repository` | | `<owner>/<repo>`, exact case |
| `branch` | `"main"` | Branch to deploy |
| `environments` | | Ordered list; one stage each. See `variables.tf` and `terraform.tfvars.example`. |
| `terraform_version` / `terragrunt_version` | `1.17.2` / `1.2.3` | Tool versions installed by the buildspecs |
| `approval_timeout_minutes` | `1440` | Manual approval timeout |
| `approval_sns_topic_arn` | `""` | Optional SNS topic for approval notifications |
| `artifact_retention_days` | `30` | Artifact (saved plan) retention |
| `log_retention_days` | `90` | Build log retention |
| `codebuild_image` / `codebuild_compute_type` | AL2023 standard 5.0 / small | Build environment |

An environment can bring its own `target_role_arn` (for example a role in a different account). Leave it empty and the module creates one limited to `resource_prefixes` and the environment's `state_bucket`.

## Outputs

`pipeline_name`, `pipeline_url`, `artifact_bucket`, `codebuild_projects`, `target_role_arns`.

## Contract with the buildspecs

Stage names and the action names `Plan`, `Apply`, `ApplyDestroy`, `CommitBaseline` are how Resolve and CommitBaseline find the baseline in the pipeline history. Do not rename them after the first run. Do not recreate the pipeline either: that erases the history, and every environment would need a new bootstrap (or a `BASELINE_OVERRIDE`).
