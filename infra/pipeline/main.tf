############################################################################
# Delivery pipeline for change-aware Terragrunt deployments.
#
# One CodePipeline (V2, QUEUED). One stage per environment, in order, each with
# Resolve -> Plan -> Approve -> Apply -> ApproveDestroy -> ApplyDestroy -> CommitBaseline.
# The baseline of an environment is the source commit of the last execution whose
# CommitBaseline action in that stage succeeded, read back from CodePipeline's own
# history. Nothing else stores it.
############################################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id    = data.aws_caller_identity.current.account_id
  partition     = data.aws_partition.current.partition
  pipeline_name = "${var.name}-iac"
  pipeline_arn  = "arn:${local.partition}:codepipeline:${var.region}:${local.account_id}:${local.pipeline_name}"

  # Action names are part of the contract with the buildspecs. Do not rename.
  actions = {
    resolve        = "Resolve"
    plan           = "Plan"
    approve        = "Approve"
    apply          = "Apply"
    approve_delete = "ApproveDestroy"
    apply_delete   = "ApplyDestroy"
    commit         = "CommitBaseline"
  }

  projects = {
    resolve = { buildspec = "ci/buildspecs/buildspec-resolve.yaml", role = "meta" }
    plan    = { buildspec = "ci/buildspecs/buildspec-plan-selective.yaml", role = "plan" }
    apply   = { buildspec = "ci/buildspecs/buildspec-apply-selective.yaml", role = "apply" }
    commit  = { buildspec = "ci/buildspecs/buildspec-commit-baseline.yaml", role = "meta" }
  }

  envs = { for e in var.environments : e.key => e }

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
# CodeBuild projects
# --------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "build" {
  for_each          = local.projects
  name              = "/aws/codebuild/${var.name}-${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_codebuild_project" "this" {
  for_each = local.projects

  name          = "${var.name}-${each.key}"
  description   = "Change-aware Terragrunt deployment: ${each.key} step"
  service_role  = aws_iam_role.codebuild[each.value.role].arn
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

    environment_variable {
      name  = "TERRAFORM_VERSION"
      value = var.terraform_version
    }

    environment_variable {
      name  = "TERRAGRUNT_VERSION"
      value = var.terragrunt_version
    }
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.build[each.key].name
    }
  }
}
