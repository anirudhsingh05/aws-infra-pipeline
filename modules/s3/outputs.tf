# All outputs are maps keyed by the bucket key used in `buckets`.

output "bucket_names" {
  description = "Map of bucket key => bucket name."
  value       = { for k, b in aws_s3_bucket.this : k => b.id }
}

output "bucket_arns" {
  description = "Map of bucket key => bucket ARN."
  value       = { for k, b in aws_s3_bucket.this : k => b.arn }
}
