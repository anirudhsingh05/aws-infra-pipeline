# Values only. Logic is in terragrunt.hcl.
locals {
  buckets = {
    "assets" = { team = "platform", force_destroy = true, versioning = true, expire_noncurrent_days = 45 }
    "logs"   = { team = "platform", force_destroy = true, versioning = false, expire_days = 90 }
  }
}