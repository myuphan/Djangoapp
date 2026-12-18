#execution role + task role 
#ECS taks is a running program, Exec role let ECS start app by reading secrect and pull ECR
#Task role let app do thing in app like connect to SSM (open a shell) into app container allow type app command for migrate and create superuser


# ═══ 1. EXECUTION ROLE: ECS uses it to SET UP the task ═══
resource "aws_iam_role" "ecs_execution" {
  name = "${var.project}-ecs-execution"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# ═══ 2. AWS-made policy: pull from ECR + write logs ═══
resource "aws_iam_role_policy_attachment" "ecs_execution" {
  role       = aws_iam_role.ecs_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}


resource "aws_iam_role_policy" "ecs_execution_secrets" {   # an inline policy; nickname "ecs_execution_secrets"
  name = "read-app-secrets"                                # label you'll see in the IAM console
  role = aws_iam_role.ecs_execution.id                     # put it INSIDE the execution role

  policy = jsonencode({                                    # the rules, converted to JSON for AWS
    Version = "2012-10-17"                                 # IAM language version (always this date)

    Statement = [                                          # [ ] = a LIST of rules (we have 2)

      {                                                    # ── rule 1 ──
        Effect   = "Allow"                                 # allow (the other option is "Deny")
        Action   = "secretsmanager:GetSecretValue"         # WHAT: read a secret's value
        Resource = [
        aws_db_instance.main.master_user_secret[0].secret_arn,
        aws_secretsmanager_secret.django_key.arn
      ]
    }]
  })
}

# ═══ 4. TASK ROLE: the running app uses it ═══
resource "aws_iam_role" "ecs_task" {
  name = "${var.project}-ecs-task"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# ═══ 5. SSM permissions for ECS Exec ═══
resource "aws_iam_role_policy" "ecs_task_exec" {
  name = "ecs-exec"
  role = aws_iam_role.ecs_task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel"
      ]
      Resource = "*"
    }]
  })
}