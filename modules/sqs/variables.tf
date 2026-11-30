variable "name_prefix" {
  description = "Prefix of every queue name, for example \"pipeline-poc-poc-dev\"."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9_-]{1,40}$", var.name_prefix))
    error_message = "name_prefix must contain only letters, digits, hyphens and underscores (2 to 41 characters)."
  }
}

variable "queues" {
  description = <<-EOT
    Map of queues keyed by a short name. The queue name is "<name_prefix>-<key>".

    Per entry:
      fifo                        (bool)   - FIFO queue (".fifo" suffix added). Default false.
      visibility_timeout_seconds  (number) - Default 30.
      message_retention_seconds   (number) - Default 345600 (4 days).
      delay_seconds               (number) - Default 0.
      receive_wait_time_seconds   (number) - Long polling wait. Default 10.
      dlq_enabled                 (bool)   - Create a dead-letter queue and redrive policy. Default true.
      max_receive_count           (number) - Receives before a message moves to the DLQ. Default 5.
      dlq_retention_seconds       (number) - Retention of the DLQ. Default 1209600 (14 days).
      kms_key_id                  (string) - KMS key for encryption. "" => SQS-managed encryption.
      team                        (string) - Owning team, emitted as a "Team" tag.
      tags                        (map)    - Extra tags, merged under the mandatory root tags.
  EOT
  type = map(object({
    fifo                       = optional(bool, false)
    visibility_timeout_seconds = optional(number, 30)
    message_retention_seconds  = optional(number, 345600)
    delay_seconds              = optional(number, 0)
    receive_wait_time_seconds  = optional(number, 10)
    dlq_enabled                = optional(bool, true)
    max_receive_count          = optional(number, 5)
    dlq_retention_seconds      = optional(number, 1209600)
    kms_key_id                 = optional(string, "")
    team                       = optional(string, "")
    tags                       = optional(map(string), {})
  }))
  default = {}

  validation {
    condition = alltrue([
      for q in values(var.queues) :
      q.visibility_timeout_seconds >= 0 && q.visibility_timeout_seconds <= 43200
    ])
    error_message = "visibility_timeout_seconds must be between 0 and 43200."
  }

  validation {
    condition = alltrue([
      for q in values(var.queues) :
      q.message_retention_seconds >= 60 && q.message_retention_seconds <= 1209600
    ])
    error_message = "message_retention_seconds must be between 60 and 1209600."
  }

  validation {
    condition     = alltrue([for q in values(var.queues) : q.max_receive_count >= 1])
    error_message = "max_receive_count must be >= 1."
  }

  validation {
    condition     = alltrue([for k in keys(var.queues) : can(regex("^[A-Za-z0-9_-]+$", k))])
    error_message = "Queue keys must contain only letters, digits, hyphens and underscores."
  }
}

variable "tags" {
  description = "Mandatory root tags. They always win over per-queue tags."
  type        = map(string)
  default     = {}
}
