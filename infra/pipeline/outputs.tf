output "pipeline_name" {
  description = "Name of the CodePipeline."
  value       = aws_codepipeline.this.name
}

output "pipeline_url" {
  description = "Console URL of the pipeline."
  value       = "https://${var.region}.console.aws.amazon.com/codesuite/codepipeline/pipelines/${aws_codepipeline.this.name}/view?region=${var.region}"
}

output "artifact_bucket" {
  description = "Pipeline artifact bucket (holds saved plans; private, encrypted, expiring)."
  value       = aws_s3_bucket.artifacts.bucket
}

output "codebuild_projects" {
  description = "CodeBuild project name per step."
  value       = { for k, p in aws_codebuild_project.this : k => p.name }
}

output "target_role_arns" {
  description = "Role assumed by Plan and Apply, per environment."
  value       = local.target_role_arns
}
