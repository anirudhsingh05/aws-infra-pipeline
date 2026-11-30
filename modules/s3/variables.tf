variable "name_prefix" {
  description = "Prefix of every bucket name, for example \"pipeline-poc-poc-dev\"."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,40}$", var.name_prefix))
    error_message = "name_prefix must be lowercase letters, digits and hyphens (2 to 41 characters)."
  }
}

variable "name_suffix" {
  description = "Optional suffix, normally the AWS account ID, so bucket names are globally unique."
  type        = string
  default     = ""
}

variable "buckets" {
  description = <<-EOT
    Map of buckets keyed by a short name. The bucket name is
    "<name_prefix>-<key>[-<name_suffix>]".

    Per entry:
      versioning              (bool)   - keep object versions. Default true.
      force_destroy           (bool)   - allow deleting a non-empty bucket. Default false.
      sse_algorithm           (string) - "AES256" or "aws:kms". Default "AES256".
      kms_key_id              (string) - KMS key ARN/ID when sse_algorithm = "aws:kms". "" => AWS-managed key.
      expire_noncurrent_days  (number) - delete old object versions after N days. Default 30.
      expire_days             (number) - delete current objects after N days. 0 disables. Default 0.
      team                    (string) - owning team, emitted as a "Team" tag.
      tags                    (map)    - extra tags, merged under the mandatory root tags.
  EOT
  type = map(object({
    versioning             = optional(bool, true)
    force_destroy          = optional(bool, false)
    sse_algorithm          = optional(string, "AES256")
    kms_key_id             = optional(string, "")
    expire_noncurrent_days = optional(number, 30)
    expire_days            = optional(number, 0)
    team                   = optional(string, "")
    tags                   = optional(map(string), {})
  }))
  default = {}

  validation {
    condition     = alltrue([for b in values(var.buckets) : contains(["AES256", "aws:kms"], b.sse_algorithm)])
    error_message = "sse_algorithm must be \"AES256\" or \"aws:kms\"."
  }

  validation {
    condition     = alltrue([for b in values(var.buckets) : b.expire_noncurrent_days >= 1 && b.expire_days >= 0])
    error_message = "expire_noncurrent_days must be >= 1 and expire_days must be >= 0."
  }

  validation {
    condition     = alltrue([for k in keys(var.buckets) : can(regex("^[a-z0-9][a-z0-9-]*$", k))])
    error_message = "Bucket keys must be lowercase letters, digits and hyphens."
  }
}

variable "tags" {
  description = "Mandatory root tags. They always win over per-bucket tags."
  type        = map(string)
  default     = {}
}
