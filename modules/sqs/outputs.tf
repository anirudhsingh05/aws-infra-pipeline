# All outputs are maps keyed by the queue key used in `queues`.

output "queue_urls" {
  description = "Map of queue key => queue URL."
  value       = { for k, q in aws_sqs_queue.this : k => q.url }
}

output "queue_arns" {
  description = "Map of queue key => queue ARN."
  value       = { for k, q in aws_sqs_queue.this : k => q.arn }
}

output "dlq_arns" {
  description = "Map of queue key => dead-letter queue ARN (only for queues with dlq_enabled)."
  value       = { for k, q in aws_sqs_queue.dlq : k => q.arn }
}
