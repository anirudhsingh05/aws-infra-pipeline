# Values only. Logic is in terragrunt.hcl.
locals {
  repositories = {
    "stage/app2/worker" = { team = "backend", image_tag_mutability = "MUTABLE", max_image_count = 20 }
  }
}
