# secrets.tf - Database connection details in Secrets Manager
#
# The secret is a single JSON document so the ECS task definition can inject
# individual keys with the ":key::" suffix in `valueFrom`. See
# ../secrets-manager/README.md for the manual equivalent and rotation notes.

resource "aws_secretsmanager_secret" "database" {
  name        = var.db_secret_name
  description = "Connection details for the webapp-cicd PostgreSQL database"

  tags = {
    Name = var.db_secret_name
  }
}

resource "aws_secretsmanager_secret_version" "database" {
  secret_id = aws_secretsmanager_secret.database.id

  secret_string = jsonencode({
    username = var.db_username
    password = random_password.db.result
    host     = aws_db_instance.webapp.address
    port     = aws_db_instance.webapp.port
    dbname   = var.db_name
    engine   = "postgres"
    sslmode  = "require"
  })
}

# The execution role is what ECS uses to resolve the `secrets` block before the
# container starts. AmazonECSTaskExecutionRolePolicy does not grant Secrets
# Manager access, so add it explicitly.
resource "aws_iam_role_policy" "execution_secrets" {
  name = "${var.execution_role_name}-secrets"
  role = aws_iam_role.execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.database.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:ViaService" = "secretsmanager.${var.aws_region}.amazonaws.com"
          }
        }
      }
    ]
  })
}

# The deploy workflow calls DescribeSecret to build the secret ARN that the
# task definition references. It never needs the password itself.
resource "aws_iam_user_policy" "github_secrets" {
  name = "github-actions-secrets"
  user = aws_iam_user.github_actions.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:DescribeSecret"]
        Resource = aws_secretsmanager_secret.database.arn
      }
    ]
  })
}
