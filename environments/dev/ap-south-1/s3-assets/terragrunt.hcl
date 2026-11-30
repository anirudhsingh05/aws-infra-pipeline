terraform {
  source = "${get_repo_root()}/modules/s3"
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
locals {
  config = read_terragrunt_config("${get_terragrunt_dir()}/config.hcl").locals
}

inputs = {
  name_prefix = "${include.env.locals.project}-${include.env.locals.environment}"
  name_suffix = include.account.locals.aws_account_number
  buckets     = local.config.buckets
  tags        = include.env.locals.common_tags
}
