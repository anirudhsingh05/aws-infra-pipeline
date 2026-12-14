############################################################################
# IAM. Least privilege per environment and step:
#   <env>-plan, <env>-apply (CodeBuild): read their own pipeline's history,
#                                        clone the source, assume their own
#                                        environment's target role.
#   target (per environment):            manage only that environment's resources and state.
#   pipeline (CodePipeline):             start the builds, use the connection, move artifacts.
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
  for_each           = local.builds
  name               = "${var.name}-${each.key}-codebuild"
  description        = "CodeBuild role for the ${each.value.kind} step of ${local.pipeline_names[each.value.env]}"
  assume_role_policy = data.aws_iam_policy_document.codebuild_trust.json
}

data "aws_iam_policy_document" "codebuild" {
  for_each = local.builds

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.build[each.key].arn}:*"]
  }

  statement {
    sid       = "Artifacts"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketLocation", "s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
  }

  # The scripts need the full Git history (baseline diff), so the source is a full clone.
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

  # The baseline and the run-order checks come from the pipeline's own history.
  statement {
    sid       = "PipelineHistory"
    actions   = ["codepipeline:ListActionExecutions", "codepipeline:GetPipelineExecution"]
    resources = [local.pipeline_arns[each.value.env]]
  }

  statement {
    sid       = "AssumeEnvironmentRole"
    actions   = ["sts:AssumeRole"]
    resources = [local.target_role_arns[each.value.env]]
  }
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
  for_each = local.managed_target_envs

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type = "AWS"
      identifiers = [
        aws_iam_role.codebuild["${each.key}-plan"].arn,
        aws_iam_role.codebuild["${each.key}-apply"].arn,
      ]
    }
  }
}

resource "aws_iam_role" "target" {
  for_each           = local.managed_target_envs
  name               = "${var.name}-${each.key}-terraform"
  description        = "Terraform role for environment ${each.key}"
  assume_role_policy = data.aws_iam_policy_document.target_trust[each.key].json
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
# CodePipeline service role (shared by the environment pipelines)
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
  description        = "Service role of the ${var.name} environment pipelines"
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
