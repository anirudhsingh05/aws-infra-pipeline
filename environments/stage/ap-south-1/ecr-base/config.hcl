# Values only. Logic is in terragrunt.hcl.
locals {
  repositories = {
    "stage/base-images" = { team = "platform", image_tag_mutability = "MUTABLE", max_image_count = 20 }
  }
}
