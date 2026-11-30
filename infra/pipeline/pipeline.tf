############################################################################
# The pipeline. Variable namespaces and artifact names are per environment
# because CodePipeline requires both to be unique within a pipeline.
############################################################################

locals {
  stage_cfg = {
    for k, e in local.envs : k => {
      ns_resolve = "Resolve${title(k)}"
      ns_plan    = "Plan${title(k)}"
      manifest   = "ManifestOutput${title(k)}"
      plan       = "PlanOutput${title(k)}"

      resolve_vars = merge(
        {
          ENV_PATH              = e.env_path
          PIPELINE_NAME         = local.pipeline_name
          PIPELINE_STAGE_NAME   = e.stage_name
          PIPELINE_EXECUTION_ID = "#{codepipeline.PipelineExecutionId}"
          SOURCE_COMMIT         = "#{SourceVariables.CommitId}"
        },
        e.bootstrap ? { BOOTSTRAP = "true" } : {},
      )

      plan_vars = {
        ENV_PATH               = e.env_path
        PIPELINE_EXECUTION_ID  = "#{codepipeline.PipelineExecutionId}"
        TARGET_ROLE_ARN        = local.target_role_arns[k]
        TARGET_ACCOUNT_ID      = e.target_account
        MANIFEST_ARTIFACT_NAME = "ManifestOutput${title(k)}"
      }

      apply_vars = {
        ENV_PATH                    = e.env_path
        PIPELINE_NAME               = local.pipeline_name
        PIPELINE_STAGE_NAME         = e.stage_name
        PIPELINE_EXECUTION_ID       = "#{codepipeline.PipelineExecutionId}"
        TARGET_ROLE_ARN             = local.target_role_arns[k]
        TARGET_ACCOUNT_ID           = e.target_account
        EXPECTED_MANIFEST_SHA256    = "#{Plan${title(k)}.MANIFEST_SHA256}"
        EXPECTED_PLAN_RESULT_SHA256 = "#{Plan${title(k)}.PLAN_RESULT_SHA256}"
        PLAN_ARTIFACT_NAME          = "PlanOutput${title(k)}"
      }

      commit_vars = {
        ENV_PATH                    = e.env_path
        PIPELINE_NAME               = local.pipeline_name
        PIPELINE_STAGE_NAME         = e.stage_name
        PIPELINE_EXECUTION_ID       = "#{codepipeline.PipelineExecutionId}"
        EXPECTED_MANIFEST_SHA256    = "#{Plan${title(k)}.MANIFEST_SHA256}"
        EXPECTED_PLAN_RESULT_SHA256 = "#{Plan${title(k)}.PLAN_RESULT_SHA256}"
        PLAN_ARTIFACT_NAME          = "PlanOutput${title(k)}"
      }
    }
  }
}

resource "aws_codepipeline" "this" {
  name           = local.pipeline_name
  role_arn       = aws_iam_role.pipeline.arn
  pipeline_type  = "V2"
  execution_mode = "QUEUED"

  artifact_store {
    type     = "S3"
    location = aws_s3_bucket.artifacts.bucket
  }

  stage {
    name = "Source"

    action {
      name             = "Source"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeStarSourceConnection"
      version          = "1"
      namespace        = "SourceVariables"
      output_artifacts = ["SourceOutput"]

      configuration = {
        ConnectionArn        = var.connection_arn
        FullRepositoryId     = var.repository
        BranchName           = var.branch
        OutputArtifactFormat = "CODEBUILD_CLONE_REF" # full clone: Resolve needs Git history
        DetectChanges        = "true"
      }
    }
  }

  dynamic "stage" {
    for_each = var.environments
    iterator = env

    content {
      name = env.value.stage_name

      action {
        name             = local.actions.resolve
        category         = "Build"
        owner            = "AWS"
        provider         = "CodeBuild"
        version          = "1"
        run_order        = 1
        namespace        = local.stage_cfg[env.value.key].ns_resolve
        input_artifacts  = ["SourceOutput"]
        output_artifacts = [local.stage_cfg[env.value.key].manifest]
        configuration = {
          ProjectName          = aws_codebuild_project.this["resolve"].name
          PrimarySource        = "SourceOutput"
          EnvironmentVariables = jsonencode([for n, v in local.stage_cfg[env.value.key].resolve_vars : { name = n, value = v, type = "PLAINTEXT" }])
        }
      }

      action {
        name             = local.actions.plan
        category         = "Build"
        owner            = "AWS"
        provider         = "CodeBuild"
        version          = "1"
        run_order        = 2
        namespace        = local.stage_cfg[env.value.key].ns_plan
        input_artifacts  = ["SourceOutput", local.stage_cfg[env.value.key].manifest]
        output_artifacts = [local.stage_cfg[env.value.key].plan]
        configuration = {
          ProjectName          = aws_codebuild_project.this["plan"].name
          PrimarySource        = "SourceOutput"
          EnvironmentVariables = jsonencode([for n, v in local.stage_cfg[env.value.key].plan_vars : { name = n, value = v, type = "PLAINTEXT" }])
        }
      }

      action {
        name               = local.actions.approve
        category           = "Approval"
        owner              = "AWS"
        provider           = "Manual"
        version            = "1"
        run_order          = 3
        timeout_in_minutes = var.approval_timeout_minutes
        configuration = merge(
          { CustomData = "Deploy ${env.value.key}: #{${local.stage_cfg[env.value.key].ns_resolve}.UNIT_COUNT} unit(s), apply required: #{${local.stage_cfg[env.value.key].ns_plan}.APPLY_REQUIRED}. Manifest #{${local.stage_cfg[env.value.key].ns_plan}.MANIFEST_SHA256}" },
          var.approval_sns_topic_arn == "" ? {} : { NotificationArn = var.approval_sns_topic_arn },
        )
      }

      action {
        name            = local.actions.apply
        category        = "Build"
        owner           = "AWS"
        provider        = "CodeBuild"
        version         = "1"
        run_order       = 4
        input_artifacts = ["SourceOutput", local.stage_cfg[env.value.key].plan]
        configuration = {
          ProjectName          = aws_codebuild_project.this["apply"].name
          PrimarySource        = "SourceOutput"
          EnvironmentVariables = jsonencode([for n, v in merge(local.stage_cfg[env.value.key].apply_vars, { APPLY_MODE = "changes" }) : { name = n, value = v, type = "PLAINTEXT" }])
        }
      }

      action {
        name               = local.actions.approve_delete
        category           = "Approval"
        owner              = "AWS"
        provider           = "Manual"
        version            = "1"
        run_order          = 5
        timeout_in_minutes = var.approval_timeout_minutes
        configuration = merge(
          { CustomData = "DESTROY gate for ${env.value.key}. Destroy required: #{${local.stage_cfg[env.value.key].ns_plan}.DESTROY_REQUIRED} (false = nothing will be destroyed). Removed units: #{${local.stage_cfg[env.value.key].ns_resolve}.DESTROY_COUNT}" },
          var.approval_sns_topic_arn == "" ? {} : { NotificationArn = var.approval_sns_topic_arn },
        )
      }

      action {
        name            = local.actions.apply_delete
        category        = "Build"
        owner           = "AWS"
        provider        = "CodeBuild"
        version         = "1"
        run_order       = 6
        input_artifacts = ["SourceOutput", local.stage_cfg[env.value.key].plan]
        configuration = {
          ProjectName          = aws_codebuild_project.this["apply"].name
          PrimarySource        = "SourceOutput"
          EnvironmentVariables = jsonencode([for n, v in merge(local.stage_cfg[env.value.key].apply_vars, { APPLY_MODE = "destroy" }) : { name = n, value = v, type = "PLAINTEXT" }])
        }
      }

      action {
        name            = local.actions.commit
        category        = "Build"
        owner           = "AWS"
        provider        = "CodeBuild"
        version         = "1"
        run_order       = 7
        input_artifacts = ["SourceOutput", local.stage_cfg[env.value.key].plan]
        configuration = {
          ProjectName          = aws_codebuild_project.this["commit"].name
          PrimarySource        = "SourceOutput"
          EnvironmentVariables = jsonencode([for n, v in local.stage_cfg[env.value.key].commit_vars : { name = n, value = v, type = "PLAINTEXT" }])
        }
      }
    }
  }
}
