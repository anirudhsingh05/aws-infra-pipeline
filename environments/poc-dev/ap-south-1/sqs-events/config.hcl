# Values only. Logic is in terragrunt.hcl.
locals {
  queues = {
    "orders"        = { team = "backend", visibility_timeout_seconds = 90, max_receive_count = 5 }
    "notifications" = { team = "backend", visibility_timeout_seconds = 45, max_receive_count = 3 }
  }
}