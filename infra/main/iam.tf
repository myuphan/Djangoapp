#execution role + task role 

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