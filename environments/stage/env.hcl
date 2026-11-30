locals {
  environment = "stage"
  region      = "ap-south-1"
  project     = "infra"

  # Mandatory tags on every resource of this environment. Units may add tags,
  # they cannot override these.
  common_tags = {
    Environment = "stage"
    Project     = "infra"
    Owner       = "platform-team"
    ManagedBy   = "terragrunt"
  }
}
