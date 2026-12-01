# variables.tf - Names and sizing for the existing deployment
#
# Defaults match the values in aws_setup.sh and the live account. Override them
# with a terraform.tfvars file if you deploy a copy under different names.

variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "af-south-1"
}

variable "vpc_name" {
  description = "Name tag of the existing shared VPC"
  type        = string
  default     = "projects-vpc"
}

variable "cluster_name" {
  description = "ECS cluster name"
  type        = string
  default     = "webapp-cicd-cluster"
}

variable "service_name" {
  description = "ECS service name"
  type        = string
  default     = "webapp-cicd-service"
}

variable "task_family" {
  description = "ECS task definition family"
  type        = string
  default     = "webapp-cicd-task"
}

variable "ecr_repository_name" {
  description = "ECR repository name"
  type        = string
  default     = "my-webapp"
}

variable "alb_name" {
  description = "Name of the internet-facing Application Load Balancer"
  type        = string
  default     = "webapp-cicd-loadbalancer"
}

variable "target_group_name" {
  description = "Name of the ALB target group registered with the ECS service"
  type        = string
  default     = "webapp-cicd-target-group"
}

variable "alb_port" {
  description = "Port the ALB listener accepts traffic on"
  type        = number
  default     = 80
}

variable "health_check_path" {
  description = "Path the ALB uses to health check ECS tasks"
  type        = string
  default     = "/"
}

variable "ecr_tagged_image_count" {
  description = "Number of most recent commit-SHA tagged ECR images to keep"
  type        = number
  default     = 1
}

variable "ecr_untagged_image_count" {
  description = "Number of most recent untagged ECR images to keep"
  type        = number
  default     = 1
}

variable "log_group_name" {
  description = "CloudWatch log group used by the container"
  type        = string
  default     = "/ecs/webapp-cicd-task"
}

variable "security_group_name" {
  description = "Security group name for the web app"
  type        = string
  default     = "webapp-cicd-sg"
}

variable "execution_role_name" {
  description = "IAM role ECS uses to pull the image and write logs"
  type        = string
  default     = "ecsTaskExecutionRole-webapp-cicd-cluster"
}

variable "github_actions_user_name" {
  description = "IAM user used by the GitHub Actions deploy job"
  type        = string
  default     = "github-actions-user"
}

variable "container_image_tag" {
  description = "Image tag for the initial task definition. The repository URI is derived from the account, region, and ECR repository name. Defaults to the tag that was live when the stack was adopted; the CI deploy job registers later revisions."
  type        = string
  default     = "8ff5431c958156f95dfc470762fa58d8e7dc99ea"
}

variable "container_port" {
  description = "Port the container listens on"
  type        = number
  default     = 3001
}

variable "cpu" {
  description = "Fargate task CPU units"
  type        = string
  default     = "256"
}

variable "memory" {
  description = "Fargate task memory in MiB"
  type        = string
  default     = "512"
}

variable "desired_count" {
  description = "Number of running tasks"
  type        = number
  default     = 1
}

variable "autoscaling_min_capacity" {
  description = "Minimum task count for Application Auto Scaling"
  type        = number
  default     = 1
}

variable "autoscaling_max_capacity" {
  description = "Maximum task count for Application Auto Scaling"
  type        = number
  default     = 3
}

variable "autoscaling_cpu_target" {
  description = "Target average CPU utilization (percent) for target tracking"
  type        = number
  # The live policy was changed to 30% during load testing (2026-11-25).
  default = 30
}

variable "autoscaling_scale_out_cooldown" {
  description = "Seconds before another scale-out activity is allowed"
  type        = number
  default     = 60
}

variable "autoscaling_scale_in_cooldown" {
  description = "Seconds before another scale-in activity is allowed"
  type        = number
  default     = 60
}

variable "environment" {
  description = "ENVIRONMENT value passed to the container"
  type        = string
  default     = "production"
}

# --- Database (RDS PostgreSQL) ---------------------------------------------

variable "db_identifier" {
  description = "RDS instance identifier"
  type        = string
  default     = "webapp-cicd-db"
}

variable "db_name" {
  description = "Initial database name created inside the RDS instance"
  type        = string
  default     = "webapp"
}

variable "db_username" {
  description = "Master username for the RDS instance"
  type        = string
  default     = "webapp"
}

variable "db_port" {
  description = "PostgreSQL port"
  type        = number
  default     = 5432
}

variable "db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_engine_version" {
  description = "PostgreSQL major version (minor upgrades are automatic)"
  type        = string
  default     = "16"
}

variable "db_allocated_storage" {
  description = "Initial storage in GiB"
  type        = number
  default     = 20
}

variable "db_max_allocated_storage" {
  description = "Upper limit for RDS storage autoscaling in GiB"
  type        = number
  default     = 100
}

variable "db_multi_az" {
  description = "Run a standby in a second AZ (costs roughly twice as much)"
  type        = bool
  default     = false
}

variable "db_backup_retention_period" {
  description = "Automated backup retention in days"
  type        = number
  default     = 7
}

variable "db_deletion_protection" {
  description = "Block accidental deletion of the database"
  type        = bool
  default     = false
}

variable "db_skip_final_snapshot" {
  description = "Skip the final snapshot on destroy (true keeps cleanup simple)"
  type        = bool
  default     = true
}

variable "db_subnet_group_name" {
  description = "DB subnet group name"
  type        = string
  default     = "webapp-cicd-db-subnet-group"
}

variable "db_security_group_name" {
  description = "Security group attached to the RDS instance"
  type        = string
  default     = "webapp-cicd-db-sg"
}

variable "db_secret_name" {
  description = "Secrets Manager secret holding the database connection details"
  type        = string
  default     = "webapp-cicd/database"
}
