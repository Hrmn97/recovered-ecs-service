# --- CloudWatch Log Group ---
resource "aws_cloudwatch_log_group" "notification" {
  name              = "/ecs/${var.environment}-${local.service_name}"
  retention_in_days = 7

  tags = local.common_tags
}

# 6th: Log retention for 7 days to keep record for past 7 days logs instead of 0