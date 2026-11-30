# Values only. Logic is in terragrunt.hcl.
locals {
  repositories = {
    "dev/app2/worker" = { team = "backend", image_tag_mutability = "MUTABLE", max_image_count = 10 }
  }
}
