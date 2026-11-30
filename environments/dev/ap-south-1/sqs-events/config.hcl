# Values only. Logic is in terragrunt.hcl.
locals {
  queues = {
    "orders"        = { team = "backend", visibility_timeout_seconds = 60, max_receive_count = 5 }
    "notifications" = { team = "backend", visibility_timeout_seconds = 30, max_receive_count = 3 }
  }
}
