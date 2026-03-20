# Terraform Debugging — `broken-ecs-service.tf`

The file `broken-ecs-service.tf` contains a Terraform config for deploying a new microservice to our ECS Fargate cluster. **It has several bugs** — a mix of misconfigurations, security issues, and things that would break at deploy time or cause runtime problems.

**Your job:**
1. Find and fix all the issues you can identify
2. Add brief inline comments explaining each fix (e.g. `# FIX: was missing X because Y`)
3. Note any improvements you'd suggest beyond the bugs (security hardening, cost optimisation, best practices)

---

## Bugs Found & Fixed

---

### Bug 1 — Invalid IAM Policy ARN
**Discovered via:** `terraform validate`

**Error:**
```
"policy_arn" (arn:aws:iam::policy/AmazonECSTaskExecutionRolePolicy) is an invalid ARN: arn: not enough sections

  with aws_iam_role_policy_attachment.task_execution_policy,
  on c6-ecs_iam.tf line 23, in resource "aws_iam_role_policy_attachment" "task_execution_policy":
  23:   policy_arn = "arn:aws:iam::policy/AmazonECSTaskExecutionRolePolicy"
```

**Fix:** Use the correct fully-qualified ARN with the `aws` partition and `service-role` path:
```hcl
# BEFORE
policy_arn = "arn:aws:iam::policy/AmazonECSTaskExecutionRolePolicy"

# AFTER
policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
```
> 📍 To get the exact ARN: **AWS Console → IAM → Policies → search `AmazonECSTaskExecutionRolePolicy` → copy ARN**

---

### Bug 2 — Wrong IAM Trust Principal
**Discovered via:** Containers not starting in ECS — logs showed permission errors

**Problem:** The role trust policy used `ec2.amazonaws.com` as the principal. This role is attached to an ECS task definition, so it can only be assumed by `ecs-tasks.amazonaws.com`. With the wrong principal, the task could never assume the role and failed silently.

```hcl
# BEFORE
Principal = {
  Service = "ec2.amazonaws.com"
}

# AFTER
Principal = {
  Service = "ecs-tasks.amazonaws.com"
}
```

---

### Bug 3 — Hardcoded MongoDB Credentials (Security Issue)
**Discovered via:** `terraform plan` output + manual review

**Problem:** The MongoDB Atlas connection URI — including the username and password — was stored as a plain `environment` variable directly in the Terraform manifest. Uploading this to a remote repository would expose the credentials publicly.

```hcl
# BEFORE — password in plaintext
environment = [
  {
    name  = "MONGODB_URI"
    value = "mongodb+srv://admin:p4ssw0rd123@cluster0.abc123.mongodb.net/notifications"
  }
]

# AFTER — value fetched securely from Secrets Manager at runtime
secrets = [
  {
    name      = "MONGODB_URI"
    valueFrom = var.mongodb_secret_arn
  }
]
```
> Create the secret in **AWS Secrets Manager**, store the full URI there, and pass its ARN as `mongodb_secret_arn` in `terraform.tfvars`. The execution role needs `secretsmanager:GetSecretValue` permission on that ARN.

---

### Bug 4 — Container Port Mapping Mismatch
**Discovered via:** `terraform plan` + ALB health check failures

**Problem:** The application runs inside the container on port `3000`, but `hostPort` was hardcoded to `8080`. In Fargate's `awsvpc` network mode, `hostPort` **must equal** `containerPort` — there is no intermediate host to remap ports. This mismatch causes the ALB health check to probe the wrong port, the target never becomes healthy, and the task gets endlessly recycled.

```hcl
# BEFORE
portMappings = [{
  containerPort = local.container_port   # 3000
  hostPort      = 8080                   # wrong
}]

# AFTER
portMappings = [{
  containerPort = local.container_port   # 3000
  hostPort      = local.container_port   # 3000 — must match in awsvpc mode
}]
```

---

### Bug 5 — Port Environment Variable Passed as Number
**Discovered via:** `terraform plan` type error

**Problem:** Container environment variable values must be strings. `local.container_port` is the integer `3000`, which causes Terraform to throw a type error at plan time — the JSON schema for `environment` requires `{ name: string, value: string }`.

```hcl
# BEFORE
{ name = "PORT", value = local.container_port }      # integer — type error

# AFTER
{ name = "PORT", value = tostring(local.container_port) }  # "3000" — correct
```

---

### Bug 6 — Security Group Completely Open to the Internet
**Discovered via:** Manual review

**Problem:** The ingress rule used `protocol = "-1"` (all protocols), on all ports, from `0.0.0.0/0` (the entire internet). This is the most permissive rule possible — any IP on any port could reach the container directly, bypassing the ALB entirely.

```hcl
# BEFORE — wide open
ingress {
  from_port   = 0
  to_port     = 0
  protocol    = "-1"
  cidr_blocks = ["0.0.0.0/0"]
}

# AFTER — ALB only, container port only
ingress {
  from_port       = local.container_port
  to_port         = local.container_port
  protocol        = "tcp"
  security_groups = [var.alb_security_group_id]
  description     = "Allow inbound from ALB only"
}
```

---

### Bug 7 — Added MongoDB Egress Port (27017)
**Discovered via:** Manual review

**Problem:** The container needs to connect outbound to MongoDB Atlas on port `27017`. Without this egress rule the connection is silently dropped at the security group level.

```hcl
# ADDED
egress {
  from_port   = 27017
  to_port     = 27017
  protocol    = "tcp"
  cidr_blocks = ["0.0.0.0/0"]
  description = "Allow outbound to MongoDB Atlas"
}
```

---

### Bug 8 — Health Check Timeout Greater Than Interval
**Discovered via:** `terraform apply` — AWS rejects the target group configuration

**Problem:** `timeout = 30` and `interval = 10`. AWS requires `timeout < interval`. You cannot wait 30 seconds for a response when checks run every 10 seconds — the configuration is rejected at apply time and the target group is never created.

```hcl
# BEFORE
health_check {
  timeout  = 30   # waiting 30s
  interval = 10   # but checking every 10s — impossible
}

# AFTER
health_check {
  timeout  = 5    # wait 5s for a response
  interval = 10   # check every 10s — timeout safely inside interval
}
```

---

### Bug 9 — CloudWatch Log Retention Set to Zero (Infinite)
**Discovered via:** Manual review

**Problem:** `retention_in_days = 0` means logs are kept forever, leading to unbounded and uncontrolled CloudWatch storage costs.

```hcl
# BEFORE
retention_in_days = 0   # never expires — costly

# AFTER
retention_in_days = 7   # keep 7 days of logs
```

---

### Bug 10 — Auto Scaling `resource_id` Uses Full ARN Instead of Cluster Name
**Discovered via:** Manual review

**Problem:** `var.ecs_cluster_id` holds the full ARN (e.g. `arn:aws:ecs:eu-west-2:123456789:cluster/prod-notification`), but `aws_appautoscaling_target.resource_id` requires the cluster **short name** in the format `service/<cluster-name>/<service-name>`. Passing the full ARN causes the autoscaling target registration to fail.

```hcl
# BEFORE — full ARN embedded in resource_id
resource_id = "service/${var.ecs_cluster_id}/${aws_ecs_service.notification.name}"
# produces: service/arn:aws:ecs:eu-west-2:123456789:cluster/prod-notification/prod-notification-service

# AFTER — extract just the cluster name after the last "/"
resource_id = "service/${regex("([^/]+)$", var.ecs_cluster_id)[0]}/${aws_ecs_service.notification.name}"
# produces: service/prod-notification/prod-notification-service
```

---