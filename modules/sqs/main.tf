############################################################################
# sqs: SQS queues from a map (for_each), each with an optional dead-letter queue.
#
# Per map key creates the queue "<name_prefix>-<key>" (".fifo" is appended for
# FIFO queues) and, when dlq_enabled, a dead-letter queue "<name>-dlq" plus the
# redrive policy that moves a message there after max_receive_count receives.
# Messages are encrypted at rest with SQS-managed keys unless a KMS key is set.
############################################################################

locals {
  base_names = {
    for k, q in var.queues :
    k => "${var.name_prefix}-${k}"
  }

  queue_names = {
    for k, q in var.queues :
    k => q.fifo ? "${local.base_names[k]}.fifo" : local.base_names[k]
  }

  dlq_names = {
    for k, q in var.queues :
    k => q.fifo ? "${local.base_names[k]}-dlq.fifo" : "${local.base_names[k]}-dlq"
  }

  dlq_keys = toset([for k, q in var.queues : k if q.dlq_enabled])
}

resource "aws_sqs_queue" "dlq" {
  for_each = local.dlq_keys

  name                        = local.dlq_names[each.key]
  fifo_queue                  = var.queues[each.key].fifo
  message_retention_seconds   = var.queues[each.key].dlq_retention_seconds
  sqs_managed_sse_enabled     = var.queues[each.key].kms_key_id == "" ? true : null
  kms_master_key_id           = var.queues[each.key].kms_key_id == "" ? null : var.queues[each.key].kms_key_id
  content_based_deduplication = var.queues[each.key].fifo ? true : null

  tags = merge(
    var.queues[each.key].team == "" ? {} : { Team = var.queues[each.key].team },
    var.queues[each.key].tags,
    var.tags,
    { Name = local.dlq_names[each.key], Purpose = "dead-letter" },
  )
}

resource "aws_sqs_queue" "this" {
  for_each = var.queues

  name                        = local.queue_names[each.key]
  fifo_queue                  = each.value.fifo
  visibility_timeout_seconds  = each.value.visibility_timeout_seconds
  message_retention_seconds   = each.value.message_retention_seconds
  delay_seconds               = each.value.delay_seconds
  receive_wait_time_seconds   = each.value.receive_wait_time_seconds
  sqs_managed_sse_enabled     = each.value.kms_key_id == "" ? true : null
  kms_master_key_id           = each.value.kms_key_id == "" ? null : each.value.kms_key_id
  content_based_deduplication = each.value.fifo ? true : null

  redrive_policy = each.value.dlq_enabled ? jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq[each.key].arn
    maxReceiveCount     = each.value.max_receive_count
  }) : null

  tags = merge(
    each.value.team == "" ? {} : { Team = each.value.team },
    each.value.tags,
    var.tags,
    { Name = local.queue_names[each.key] },
  )
}
