variable "name" {
  description = "Name prefix for every pipeline resource (pipelines, CodeBuild projects, roles, buckets)."
  type        = string
  default     = "infra"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,30}$", var.name))
    error_message = "name must be 3 to 31 lowercase letters, digits or hyphens."
  }
}

variable "region" {
  description = "AWS region of the pipelines, their CodeBuild projects and the artifact bucket."
  type        = string
  default     = "ap-south-1"
}

variable "connection_arn" {
  description = "ARN of an AVAILABLE AWS CodeConnections connection to the source repository (created and authorized in the console)."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:(codeconnections|codestar-connections):[a-z0-9-]+:[0-9]{12}:connection/.+$", var.connection_arn))
    error_message = "connection_arn must be a CodeConnections connection ARN."
  }
}

variable "repository" {
  description = "Source repository as \"<owner>/<name>\", exact case."
  type        = string
}

variable "branch" {
  description = "Branch whose commits are deployed."
  type        = string
  default     = "main"
}

variable "terraform_version" {
  description = "Terraform version installed by ci/scripts/install-tools.sh."
  type        = string
  default     = "1.17.2"
}

variable "terragrunt_version" {
  description = "Terragrunt version installed by ci/scripts/install-tools.sh (1.x)."
  type        = string
  default     = "1.2.3"
}

variable "environments" {
  description = <<-EOT
    Environments. Each one gets its own pipeline (<name>-<key>) with Source, Plan, Approval and Apply.
      key                short name, used in resource names (for example "dev")
      env_path           Terragrunt root of the environment, relative to the repository root
      target_role_arn    role Plan and Apply assume; leave "" to let this module create one in this account
      target_account     account ID the role must belong to
      state_bucket       Terraform state bucket of the environment (used for the created target role)
      bootstrap          true only for the environment's first run (plans every unit)
      plan_variables     extra Plan action variables for one-off switches, for example
                         { BASELINE_OVERRIDE = "<sha>" } or { FULL_MODE = "true" }
      trigger_paths      file paths whose changes start the pipeline; default: the environment and modules/
      resource_prefixes  resource name prefixes the created target role may manage, by service
  EOT
  type = list(object({
    key             = string
    env_path        = string
    target_role_arn = optional(string, "")
    target_account  = string
    state_bucket    = string
    bootstrap       = optional(bool, false)
    plan_variables  = optional(map(string), {})
    trigger_paths   = optional(list(string), [])
    resource_prefixes = optional(object({
      ecr = optional(list(string), [])
      s3  = optional(list(string), [])
      sqs = optional(list(string), [])
    }), {})
  }))

  validation {
    condition     = length(var.environments) >= 1 && length(distinct([for e in var.environments : e.key])) == length(var.environments)
    error_message = "environments must contain at least one entry and keys must be unique."
  }

  validation {
    condition     = alltrue([for e in var.environments : can(regex("^[a-z0-9][a-z0-9-]{1,15}$", e.key))])
    error_message = "environment keys must be 2 to 16 lowercase letters, digits or hyphens."
  }
}

variable "execution_mode" {
  description = "CodePipeline execution mode. QUEUED runs one execution at a time per stage, in arrival order."
  type        = string
  default     = "QUEUED"

  validation {
    condition     = contains(["QUEUED", "SUPERSEDED"], var.execution_mode)
    error_message = "execution_mode must be QUEUED or SUPERSEDED (PARALLEL would let two applies race on one environment)."
  }
}

variable "approval_timeout_minutes" {
  description = "How long a manual approval waits before it times out (CodePipeline maximum is 86400)."
  type        = number
  default     = 1440
}

variable "approval_sns_topic_arn" {
  description = "Optional SNS topic notified for every approval."
  type        = string
  default     = ""
}

variable "artifact_retention_days" {
  description = "Days before pipeline artifacts (including saved plans) are deleted."
  type        = number
  default     = 30
}

variable "log_retention_days" {
  description = "CloudWatch log retention for the CodeBuild projects."
  type        = number
  default     = 90
}

variable "codebuild_image" {
  description = "CodeBuild image for every project."
  type        = string
  default     = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
}

variable "codebuild_compute_type" {
  description = "CodeBuild compute type for every project."
  type        = string
  default     = "BUILD_GENERAL1_SMALL"
}

variable "tags" {
  description = "Extra tags applied to every resource."
  type        = map(string)
  default     = {}
}
