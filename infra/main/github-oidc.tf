#look up AWS account ID 
data "aws_caller_identity" "current" {}
#1. Create a trust setting in AWS -- token from GH are trustworthy

#REFER TO step 2 in CD.yml where Token is created
#accept tokens signed by GitHub (ANY repo, any user)
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
  #only accept token are made for STS 
  client_id_list = ["sts.amazonaws.com"]
}


#One github provider in account , but can configure policies for different GH repo to work together

#2. Role and trust policies

resource "aws_iam_role" "github_deploy" {
  name = "${var.project}-github-deploy"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          #the token must be for AWS STS
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          #and come from this rpo
          "token.actions.githubusercontent.com:sub" = "repo:myuphan/Djangoapp:ref:refs/heads/main"

        }
      }
    }]
  })
}
#.3 Policy - each rule match a step in cd.yml

# GET THE PW
resource "aws_iam_role_policy" "github_deploy" {
  name = "deploy-Djangoapp"
  role = aws_iam_role.github_deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrLogin"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      #PUSH THE IMAGE ONLY TO DJANGO to ECR repo step 4 in cd.yml and final step 
      {
        Sid    = "Ecrpush"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage",
          "ecr:BatchGetImage"
        ]
        Resource = aws_ecr_repository.app.arn
      },
      # cd.yml step 5,6 give the permssion to download the recipe (task def) live in ECS and registrer a new version and check the migration
      {
        Sid      = "TaskDefinition"
        Effect   = "Allow"
        Action   = ["ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition", "ecs:DescribeTasks"]
        Resource = "*"
      },
      #cd.yml step 7 allow GH talk to manager to run the new task def and check health
      {
        Sid      = "DeployService"
        Effect   = "Allow"
        Action   = ["ecs:UpdateService", "ecs:DescribeServices"]
        Resource = aws_ecs_service.app.id
      },
      #cd.yml step 7 allow run task , like manage.py migrate to update db 
      {
        Sid      = "RunMigrations"
        Effect   = "Allow"
        Action   = "ecs:RunTask"
        Resource = "arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task-definition/${var.project}:*"

      },

      {
        Sid    = "PassTaskRoles"
        Effect = "Allow"
        Action = "iam:PassRole"
        #what role
        Resource = [aws_iam_role.ecs_execution.arn, aws_iam_role.ecs_task.arn]
        #only to ecs service 
        Condition = {
          StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" }
        }
      }


    ]

  })

}