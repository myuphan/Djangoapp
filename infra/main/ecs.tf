#cluster, task def, service == app machine

#===1. cluster + logs===

resource "aws_ecs_cluster" "main" {
  name = var.project
}
resource "aws_cloudwatch_log_group" "app" {
  name = "/ecs/${var.project}"
}

#===2.task def===

resource "aws_ecs_task_definition" "app" {
  family                   = var.project
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn


  container_definitions = jsonencode([{
    name         = "web"
    image        = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"
    portMappings = [{ containerPort = var.app_port }]

    environment = [
      { name = "DJANGO_DEBUG", value = "False" },
      #Point to ALB
      { name = "DJANGO_ALLOWED_HOSTS", value = aws_lb.app.dns_name },
      #point to rds address
      { name = "POSTGRES_HOST", value = aws_db_instance.main.address },
      { name = "POSTGRES_PORT", value = "5432" },
      #match with rds.tf 
      { name = "POSTGRES_DB", value = "djangoapp" },
      { name = "POSTGRES_USER", value = "djangoapp" },
      { name = "POSTGRES_SSLMODE", value = "verify-full" },
    ]

    secrets = [
      # RDS password, from RDS's box rotate every 7 days -> get most current::
      { name = "POSTGRES_PASSWORD", valueFrom = "${aws_db_instance.main.master_user_secret[0].secret_arn}:password::" },
      # Django key, from our box in secrets.tf
      { name = "DJANGO_SECRET_KEY", valueFrom = aws_secretsmanager_secret.django_key.arn }
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.app.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "web"
      }
    }

  }])
}

# ===3.service: the manager===

resource "aws_ecs_service" "app" {
  name                   = var.project
  cluster                = aws_ecs_cluster.main.id
  task_definition        = aws_ecs_task_definition.app.arn
  desired_count          = 1
  launch_type            = "FARGATE"
  enable_execute_command = true

  network_configuration {
    subnets          = [aws_subnet.public_a.id, aws_subnet.public_b.id]
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = true
  }
  #fill target group with running machine 
  load_balancer {
    #which target group to fill 
    target_group_arn = aws_lb_target_group.app.arn
    #which IP fill in the target group
    container_name = "web"
    container_port = var.app_port
  }
  # ecs.tf, inside resource "aws_ecs_service" "app"
  lifecycle {
  ignore_changes = [task_definition]
  }

  depends_on = [aws_lb_listener.http]
}

#repo_url is full address of ECR : ~which version to run : v1~


