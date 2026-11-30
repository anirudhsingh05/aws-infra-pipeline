############################################################################
# IAM. Least privilege per step:
#   meta  (Resolve, CommitBaseline): read pipeline history, clone the source. No target access.
#   plan  (Plan):                    assume the environment target roles.
#   apply (Apply, ApplyDestroy):     assume the environment target roles, read pipeline history.
#   target (per environment):        manage only that environment's resources and state.
############################################################################

data "aws_iam_policy_document" "codebuild_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "codebuild" {
  for_each           = toset(["meta", "plan", "apply"])
  name               = "${var.name}-cb-${each.key}"
  description        = "CodeBuild role for the ${each.key} steps of ${local.pipeline_name}"
  assume_role_policy = data.aws_iam_policy_document.codebuild_trust.json
}

data "aws_iam_policy_document" "codebuild_common" {
  statement {
    sid     = "Logs"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [
      for g in aws_cloudwatch_log_group.build : "${g.arn}:*"
    ]
  }

  statement {
    sid       = "Artifacts"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketLocation", "s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
  }

  statement {
    sid       = "FullClone"
    actions   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
    resources = [var.connection_arn]
    condition {
      test     = "StringEquals"
      variable = "codeconnections:FullRepositoryId"
      values   = [var.repository]
    }
  }
}

data "aws_iam_policy_document" "history" {
  statement {
    sid       = "PipelineHistory"
    actions   = ["codepipeline:ListActionExecutions", "codepipeline:GetPipelineExecution"]
    resources = [local.pipeline_arn]
  }
}

data "aws_iam_policy_document" "assume_targets" {
  statement {
    sid       = "AssumeEnvironmentRoles"
    actions   = ["sts:AssumeRole"]
    resources = values(local.target_role_arns)
  }
}

data "aws_iam_policy_document" "codebuild" {
  for_each = {
    meta  = [data.aws_iam_policy_document.codebuild_common.json, data.aws_iam_policy_document.history.json]
    plan  = [data.aws_iam_policy_document.codebuild_common.json, data.aws_iam_policy_document.assume_targets.json]
    apply = [data.aws_iam_policy_document.codebuild_common.json, data.aws_iam_policy_document.assume_targets.json, data.aws_iam_policy_document.history.json]
  }
  source_policy_documents = each.value
}

resource "aws_iam_role_policy" "codebuild" {
  for_each = aws_iam_role.codebuild
  name     = "inline"
  role     = each.value.id
  policy   = data.aws_iam_policy_document.codebuild[each.key].json
}

# --------------------------------------------------------------------------
# Target roles (only for environments that did not bring their own)
# --------------------------------------------------------------------------
data "aws_iam_policy_document" "target_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.codebuild["plan"].arn, aws_iam_role.codebuild["apply"].arn]
    }
  }
}

resource "aws_iam_role" "target" {
  for_each           = local.managed_target_envs
  name               = "${var.name}-tf-admin-${each.key}"
  description        = "Terraform role for environment ${each.key}"
  assume_role_policy = data.aws_iam_policy_document.target_trust.json
}

data "aws_iam_policy_document" "target" {
  for_each = local.managed_target_envs

  statement {
    sid       = "State"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = ["arn:${local.partition}:s3:::${each.value.state_bucket}"]
  }

  statement {
    sid       = "StateObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:${local.partition}:s3:::${each.value.state_bucket}/*"]
  }

  dynamic "statement" {
    for_each = length(each.value.resource_prefixes.ecr) > 0 ? [1] : []
    content {
      sid       = "Ecr"
      actions   = ["ecr:*"]
      resources = [for p in each.value.resource_prefixes.ecr : "arn:${local.partition}:ecr:${var.region}:${each.value.target_account}:repository/${p}*"]
    }
  }

  dynamic "statement" {
    for_each = length(each.value.resource_prefixes.s3) > 0 ? [1] : []
    content {
      sid     = "S3"
      actions = ["s3:*"]
      resources = flatten([
        for p in each.value.resource_prefixes.s3 : ["arn:${local.partition}:s3:::${p}*", "arn:${local.partition}:s3:::${p}*/*"]
      ])
    }
  }

  dynamic "statement" {
    for_each = length(each.value.resource_prefixes.sqs) > 0 ? [1] : []
    content {
      sid       = "Sqs"
      actions   = ["sqs:*"]
      resources = [for p in each.value.resource_prefixes.sqs : "arn:${local.partition}:sqs:${var.region}:${each.value.target_account}:${p}*"]
    }
  }
}

resource "aws_iam_role_policy" "target" {
  for_each = local.managed_target_envs
  name     = "inline"
  role     = aws_iam_role.target[each.key].id
  policy   = data.aws_iam_policy_document.target[each.key].json
}

# --------------------------------------------------------------------------
# CodePipeline service role
# --------------------------------------------------------------------------
data "aws_iam_policy_document" "pipeline_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codepipeline.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "pipeline" {
  name               = "${var.name}-codepipeline"
  description        = "Service role of ${local.pipeline_name}"
  assume_role_policy = data.aws_iam_policy_document.pipeline_trust.json
}

data "aws_iam_policy_document" "pipeline" {
  statement {
    sid       = "Artifacts"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketVersioning", "s3:GetBucketLocation", "s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
  }

  statement {
    sid       = "Builds"
    actions   = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
    resources = [for p in aws_codebuild_project.this : p.arn]
  }

  statement {
    sid       = "Source"
    actions   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
    resources = [var.connection_arn]
  }

  dynamic "statement" {
    for_each = var.approval_sns_topic_arn == "" ? [] : [1]
    content {
      sid       = "ApprovalNotifications"
      actions   = ["sns:Publish"]
      resources = [var.approval_sns_topic_arn]
    }
  }
}

resource "aws_iam_role_policy" "pipeline" {
  name   = "inline"
  role   = aws_iam_role.pipeline.id
  policy = data.aws_iam_policy_document.pipeline.json
}
