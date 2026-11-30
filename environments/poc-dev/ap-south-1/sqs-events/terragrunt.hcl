terraform {
  source = "${get_repo_root()}/modules/sqs"
}
include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "env" {
  path           = find_in_parent_folders("env.hcl")
  expose         = true
  merge_strategy = "no_merge"
}

include "account" {
  path           = find_in_parent_folders("account.hcl")
  expose         = true
  merge_strategy = "no_merge"
}
# Real dependency: consumes s3-assets outputs. Mocks are allowed ONLY for init and
# validate, so a mock value can never end up in a saved plan.
dependency "s3" {
  config_path = "../s3-assets"

  mock_outputs_allowed_terraform_commands = ["init", "validate"]
  mock_outputs = {
    bucket_names = { "mock" = "mock-bucket" }
  }
}

locals {
  config = read_terragrunt_config("${get_terragrunt_dir()}/config.hcl").locals
}

inputs = {
  name_prefix = "pipeline-poc-${include.env.locals.environment}"
  queues = {
    for k, q in local.config.queues : k => merge(q, {
      tags = { ArchiveBucket = dependency.s3.outputs.bucket_names["assets"] }
    })
  }
  tags = include.env.locals.common_tags
}