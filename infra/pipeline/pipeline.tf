############################################################################
# One pipeline per environment: Source -> Plan -> Approval -> Apply.
#
# The namespaces, action variables and action names below are the contract
# with ci/scripts: the scripts read PIPELINE_NAME, PIPELINE_EXECUTION_ID and
# the PlanVars hashes from them, and find the baseline by the action names
# "Plan" and "Apply". Do not rename them after the first run.
############################################################################

locals {
  action_vars = {
    for k, e in local.envs : k => {
      plan = merge(
        {
          PIPELINE_NAME         = local.pipeline_names[k]
          PIPELINE_EXECUTION_ID = "#{codepipeline.PipelineExecutionId}"
          SOURCE_COMMIT         = "#{SourceVariables.CommitId}"
        },
        e.bootstrap ? { BOOTSTRAP = "true" } : {},
        e.plan_variables,
      )
      apply = {
        PIPELINE_NAME               = local.pipeline_names[k]
        PIPELINE_EXECUTION_ID       = "#{codepipeline.PipelineExecutionId}"
        EXPECTED_MANIFEST_SHA256    = "#{PlanVars.MANIFEST_SHA256}"
        EXPECTED_PLAN_RESULT_SHA256 = "#{PlanVars.PLAN_RESULT_SHA256}"
        PLAN_ARTIFACT_NAME          = "PlanOutput"
      }
    }
  }

  trigger_paths = {
    for k, e in local.envs : k => length(e.trigger_paths) > 0 ? e.trigger_paths : ["${e.env_path}/**", "modules/**"]
  }
}

resource "aws_codepipeline" "this" {
  for_each = local.envs

  name           = local.pipeline_names[each.key]
  role_arn       = aws_iam_role.pipeline.arn
  pipeline_type  = "V2"
  execution_mode = var.execution_mode

  artifact_store {
    type     = "S3"
    location = aws_s3_bucket.artifacts.bucket
  }

  # Start only for commits that touch this environment or a shared module.
  trigger {
    provider_type = "CodeStarSourceConnection"
    git_configuration {
      source_action_name = "Source"
      push {
        branches {
          includes = [var.branch]
        }
        file_paths {
          includes = local.trigger_paths[each.key]
        }
      }
    }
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
        OutputArtifactFormat = "CODEBUILD_CLONE_REF" # full clone: the baseline diff needs Git history
        DetectChanges        = "true"
      }
    }
  }

  stage {
    name = "Plan"

    action {
      name             = "Plan"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      version          = "1"
      namespace        = "PlanVars"
      input_artifacts  = ["SourceOutput"]
      output_artifacts = ["PlanOutput"]

      configuration = {
        ProjectName          = aws_codebuild_project.this["${each.key}-plan"].name
        EnvironmentVariables = jsonencode([for n, v in local.action_vars[each.key].plan : { name = n, value = v, type = "PLAINTEXT" }])
      }
    }
  }

  stage {
    name = "Approval"

    action {
      name               = "Approve"
      category           = "Approval"
      owner              = "AWS"
      provider           = "Manual"
      version            = "1"
      timeout_in_minutes = var.approval_timeout_minutes

      configuration = merge(
        {
          CustomData = join(" ", [
            "${each.key} (account ${each.value.target_account}):",
            "#{PlanVars.UNIT_COUNT} unit(s) planned, #{PlanVars.DESTROY_COUNT} removed unit(s), DESTROY=#{PlanVars.DESTROY_REQUIRED}.",
            "Mode #{PlanVars.RESOLVE_MODE}, baseline #{PlanVars.BASELINE_COMMIT}.",
            "Review the plan and destroy plan in the Plan build log before approving.",
          ])
        },
        var.approval_sns_topic_arn == "" ? {} : { NotificationArn = var.approval_sns_topic_arn },
      )
    }
  }

  stage {
    name = "Apply"

    action {
      name            = "Apply"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["SourceOutput", "PlanOutput"]

      configuration = {
        ProjectName          = aws_codebuild_project.this["${each.key}-apply"].name
        PrimarySource        = "SourceOutput"
        EnvironmentVariables = jsonencode([for n, v in local.action_vars[each.key].apply : { name = n, value = v, type = "PLAINTEXT" }])
      }
    }
  }
}
