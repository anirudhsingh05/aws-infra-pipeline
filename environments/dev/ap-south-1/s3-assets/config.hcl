# Values only. Logic is in terragrunt.hcl.
locals {
  buckets = {
    "assets" = { team = "platform", versioning = true, expire_noncurrent_days = 30 }
    "logs"   = { team = "platform", versioning = false, expire_days = 90 }
  }
}
