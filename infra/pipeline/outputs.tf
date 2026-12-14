output "pipelines" {
  description = "Pipeline name and console URL per environment."
  value = {
    for k, p in aws_codepipeline.this : k => {
      name = p.name
      url  = "https://${var.region}.console.aws.amazon.com/codesuite/codepipeline/pipelines/${p.name}/view?region=${var.region}"
    }
  }
}

output "artifact_bucket" {
  description = "Pipeline artifact bucket (holds saved plans; private, encrypted, expiring)."
  value       = aws_s3_bucket.artifacts.bucket
}

output "codebuild_projects" {
  description = "CodeBuild project name per environment and step (<env>-plan, <env>-apply)."
  value       = { for k, p in aws_codebuild_project.this : k => p.name }
}

output "target_role_arns" {
  description = "Role assumed by Plan and Apply, per environment."
  value       = local.target_role_arns
}
