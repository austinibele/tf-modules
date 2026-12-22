output "arn" {
  description = "The function's ARN, for a behavior's viewer-request association."
  value       = aws_cloudfront_function.this.arn
}

output "name" {
  description = "The function's name."
  value       = aws_cloudfront_function.this.name
}

output "guard_version" {
  description = "The guard's version: the first 8 characters of a hash of its code and patterns. Every log line carries it."
  value       = local.guard_version
}

output "code_bytes" {
  description = "The rendered function's size in bytes (CloudFront's limit is 10,240)."
  value       = local.code_bytes
}
