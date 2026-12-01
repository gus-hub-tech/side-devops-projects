# database.tf - RDS PostgreSQL for the web app
#
# Unlike the ECS/ALB resources in imports.tf, the database is new: nothing with
# these names exists in the account yet, so `terraform apply` creates it. The
# instance lives in the shared VPC's private subnets and only accepts port 5432
# from the webapp security group (the ALB and the Fargate tasks share it).
#
# The equivalent AWS CLI walkthrough is in ../database/README.md.

resource "aws_db_subnet_group" "webapp" {
  name        = var.db_subnet_group_name
  description = "Private subnets for the webapp-cicd PostgreSQL instance"
  subnet_ids  = data.aws_subnets.private.ids

  tags = {
    Name = var.db_subnet_group_name
  }
}

resource "aws_security_group" "database" {
  name        = var.db_security_group_name
  description = "PostgreSQL access for the webapp CI/CD tasks"
  vpc_id      = data.aws_vpc.projects.id

  tags = {
    Name = var.db_security_group_name
  }
}

# Reference the webapp security group instead of a CIDR so only the tasks (and
# the ALB, which is harmless here) can open a database connection.
resource "aws_security_group_rule" "database_from_webapp" {
  type                     = "ingress"
  description              = "PostgreSQL from the webapp ECS tasks"
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  security_group_id        = aws_security_group.database.id
  source_security_group_id = aws_security_group.webapp.id
}

# Generated once and stored in both RDS and Secrets Manager. Terraform keeps it
# in state (as it does any sensitive value), so protect the state file.
resource "random_password" "db" {
  length           = 32
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>?"
}

resource "aws_db_instance" "webapp" {
  identifier = var.db_identifier

  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.db_username
  password = random_password.db.result
  port     = var.db_port

  db_subnet_group_name   = aws_db_subnet_group.webapp.name
  vpc_security_group_ids = [aws_security_group.database.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az

  backup_retention_period    = var.db_backup_retention_period
  backup_window              = "03:00-04:00"
  maintenance_window         = "sun:04:00-sun:05:00"
  auto_minor_version_upgrade = true

  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = var.db_skip_final_snapshot
  final_snapshot_identifier = var.db_skip_final_snapshot ? null : "${var.db_identifier}-final"

  apply_immediately = true

  tags = {
    Name = var.db_identifier
  }
}
