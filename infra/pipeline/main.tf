############################################################################
# Delivery pipelines for change-aware Terragrunt deployments.
#
# One CodePipeline (V2) per environment: Source -> Plan -> Approval -> Apply.
# Plan selects only the units changed since the environment's baseline and also
# makes destroy plans for removed units; the one Approval covers both; Apply
# applies the changes, then the destroys. The baseline is the source commit of
# the pipeline's last execution whose Apply succeeded, read back from
# CodePipeline's own history. Nothing else stores it.
############################################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  envs = { for e in var.environments : e.key => e }

  pipeline_names = { for k, e in local.envs : k => "${var.name}-${k}" }
  pipeline_arns  = { for k, n in local.pipeline_names : k => "arn:${local.partition}:codepipeline:${var.region}:${local.account_id}:${n}" }

  # One plan and one apply project per environment. Project-level variables
  # carry everything that is fixed for the environment.
  buildspecs = {
    plan  = "ci/buildspecs/buildspec-plan.yaml"
    apply = "ci/buildspecs/buildspec-apply.yaml"
  }
  builds = merge([
    for k, e in local.envs : {
      for kind, spec in local.buildspecs : "${k}-${kind}" => {
        env       = k
        kind      = kind
        buildspec = spec
      }
    }
  ]...)

  managed_target_envs = { for k, e in local.envs : k => e if e.target_role_arn == "" }

  target_role_arns = {
    for k, e in local.envs :
    k => e.target_role_arn != "" ? e.target_role_arn : aws_iam_role.target[k].arn
  }
}

# --------------------------------------------------------------------------
# Artifact bucket (saved plans can contain secrets: private, encrypted, short-lived)
# --------------------------------------------------------------------------
resource "aws_s3_bucket" "artifacts" {
  bucket        = "${var.name}-artifacts-${local.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    id     = "expire-artifacts"
    status = "Enabled"
    filter {}
    expiration {
      days = var.artifact_retention_days
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "artifacts_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket     = aws_s3_bucket.artifacts.id
  policy     = data.aws_iam_policy_document.artifacts_tls_only.json
  depends_on = [aws_s3_bucket_public_access_block.artifacts]
}

# --------------------------------------------------------------------------
# CodeBuild projects: <name>-<env>-plan and <name>-<env>-apply
# --------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "build" {
  for_each          = local.builds
  name              = "/aws/codebuild/${var.name}-${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_codebuild_project" "this" {
  for_each = local.builds

  name          = "${var.name}-${each.key}"
  description   = "Change-aware Terragrunt deployment: ${each.value.kind} for ${each.value.env}"
  service_role  = aws_iam_role.codebuild[each.key].arn
  build_timeout = 60

  source {
    type      = "CODEPIPELINE"
    buildspec = each.value.buildspec
  }

  artifacts {
    type = "CODEPIPELINE"
  }

  environment {
    type         = "LINUX_CONTAINER"
    image        = var.codebuild_image
    compute_type = var.codebuild_compute_type

    dynamic "environment_variable" {
      for_each = {
        ENV_PATH           = local.envs[each.value.env].env_path
        TARGET_ROLE_ARN    = local.target_role_arns[each.value.env]
        TARGET_ACCOUNT_ID  = local.envs[each.value.env].target_account
        TERRAFORM_VERSION  = var.terraform_version
        TERRAGRUNT_VERSION = var.terragrunt_version
      }
      content {
        name  = environment_variable.key
        value = environment_variable.value
      }
    }
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.build[each.key].name
    }
  }
}
