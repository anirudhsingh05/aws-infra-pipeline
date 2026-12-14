# `infra/pipeline`: the delivery pipelines as code

Terraform for everything the deployment pipelines need. Every environment in `environments` gets:

| Resource | Purpose |
|---|---|
| `aws_codepipeline.this["<env>"]` | V2 pipeline `<name>-<env>`: Source → Plan → Approval → Apply, push trigger filtered to the environment and `modules/` |
| `aws_codebuild_project.this["<env>-plan"]`, `["<env>-apply"]` | Run `ci/buildspecs/buildspec-plan.yaml` and `buildspec-apply.yaml` with the environment's variables |
| `aws_iam_role.codebuild["<env>-plan"]`, `["<env>-apply"]` | Read this pipeline's history, clone the source, assume this environment's target role |
| `aws_iam_role.target["<env>"]` | Role Plan and Apply assume; only this environment's resources and state (unless the environment brings its own `target_role_arn`) |
| `aws_cloudwatch_log_group.build["<env>-<step>"]` | Build logs with a retention period |

Shared by all environments:

| Resource | Purpose |
|---|---|
| `aws_iam_role.pipeline` | CodePipeline service role |
| `aws_s3_bucket.artifacts` | Artifact store: private, encrypted, TLS only, expiring (saved plans can contain secrets) |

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

First run of every environment: set `bootstrap = true` for it. After its first successful Apply, set it to `false` and apply again.

## Inputs

| Name | Default | Description |
|---|---|---|
| `name` | `"infra"` | Prefix of every resource name; pipelines are `<name>-<env>` |
| `region` | `"ap-south-1"` | Region of the pipelines |
| `connection_arn` | | CodeConnections connection ARN (must be `Available`) |
| `repository` | | `<owner>/<repo>`, exact case |
| `branch` | `"main"` | Branch to deploy |
| `environments` | | One pipeline each. See `variables.tf` and `terraform.tfvars.example`. |
| `execution_mode` | `"QUEUED"` | `QUEUED` or `SUPERSEDED` |
| `terraform_version` / `terragrunt_version` | `1.17.2` / `1.2.3` | Tool versions installed by `ci/scripts/install-tools.sh` |
| `approval_timeout_minutes` | `1440` | Manual approval timeout |
| `approval_sns_topic_arn` | `""` | Optional SNS topic for approval notifications |
| `artifact_retention_days` | `30` | Artifact (saved plan) retention |
| `log_retention_days` | `90` | Build log retention |
| `codebuild_image` / `codebuild_compute_type` | AL2023 standard 5.0 / small | Build environment |

Per environment: `key`, `env_path`, `target_account`, `state_bucket`, and optionally `target_role_arn` (for example a role in another account), `bootstrap`, `plan_variables` (one-off switches such as `BASELINE_OVERRIDE`), `trigger_paths` and `resource_prefixes` (what the created target role may manage).

## Outputs

`pipelines` (name and console URL per environment), `artifact_bucket`, `codebuild_projects`, `target_role_arns`.

## Contract with `ci/scripts`

The scripts depend on these settings, which `pipeline.tf` creates:

- the namespaces `SourceVariables` (Source) and `PlanVars` (Plan);
- the action variables on Plan (`PIPELINE_NAME`, `PIPELINE_EXECUTION_ID`, `SOURCE_COMMIT`) and Apply (`PIPELINE_NAME`, `PIPELINE_EXECUTION_ID`, `EXPECTED_MANIFEST_SHA256`, `EXPECTED_PLAN_RESULT_SHA256`, `PLAN_ARTIFACT_NAME`);
- the action names `Plan` and `Apply`, by which the baseline is found in the pipeline history;
- `codepipeline:ListActionExecutions` and `codepipeline:GetPipelineExecution` for both CodeBuild roles.

Do not rename the actions after the first run, and do not recreate a pipeline: either erases its history, and the environment would need a new bootstrap (or a `BASELINE_OVERRIDE`).
