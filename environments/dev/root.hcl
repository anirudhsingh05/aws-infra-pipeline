############################################################################
# Root configuration of one environment. Every unit includes it.
#
# State: one bucket per environment, one key per unit (path-based), S3 native
# locking. The bucket is created once, outside this repository.
############################################################################

locals {
  env     = read_terragrunt_config(find_in_parent_folders("env.hcl")).locals
  account = read_terragrunt_config(find_in_parent_folders("account.hcl")).locals
}

# Credentials are assumed before Terragrunt runs (the pipeline assumes the
# environment's target role), so the provider uses ambient credentials.
generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
provider "aws" {
  region              = "${local.env.region}"
  allowed_account_ids = ["${local.account.aws_account_number}"]
}
EOF
}

remote_state {
  backend = "s3"
  generate = {
    path      = "state.tf"
    if_exists = "overwrite_terragrunt"
  }

  config = {
    bucket       = "${local.env.project}-${local.env.environment}-tfstate-${local.account.aws_account_number}"
    key          = "${path_relative_to_include()}/terraform.tfstate"
    region       = local.env.region
    encrypt      = true
    use_lockfile = true

    disable_bucket_update = true
  }
}
