# Terraform for the CI/CD pipeline

This configuration codifies the AWS resources created by `../aws-script/aws_setup.sh`:

- ECR repository with scan-on-push and a lifecycle policy (1 tagged, 1 untagged)
- ECS Fargate cluster, task definition, and service
- Internet-facing ALB, one IP target group, and an HTTP listener on port 80
- CloudWatch log group
- Security group exposing ports `80` (ALB) and `3001` (task)
- ECS task execution role
- GitHub Actions IAM user and its ECS/ECR policy attachments
- Application Auto Scaling target and CPU target-tracking policy (30%)
- RDS for PostgreSQL instance, private DB subnet group, and DB security group
- Secrets Manager secret with the connection details, plus the execution-role
  policy that lets ECS inject the secret into the task
- Lookups (data sources) for the shared `projects-vpc` and its public and
  private subnets

The VPC, subnets, route tables, and internet gateway belong to the shared
infrastructure and are not managed here. The database and secret are **new**
resources (nothing existed in the account), so they are created rather than
imported; see `../database/README.md` and `../secrets-manager/README.md` for the
manual equivalents.

## Adopt the existing stack

`imports.tf` maps the live resource IDs to the Terraform addresses. The first
`terraform apply` imports them instead of creating duplicates.

```bash
cd aws/project-2-cicd-pipeline/terraform
terraform init
terraform plan
terraform apply
```

Review the plan before applying. The first run imports the existing stack; it
also **adds** the database, secret, DB network objects, and two IAM policies
(and recreates the ALB if it was deleted out of band). The state currently
tracks the live task definition revision `:25`. If CI registers a newer task
definition revision later, update
the `:25` in `imports.tf` to the revision Terraform should adopt;
`ignore_changes` keeps CI in control of revisions while Terraform owns the rest
of the service configuration.

The ALB, target group, and listener are **not** in `imports.tf`. They are deleted
and recreated regularly, and their ARNs change each time, so the only stable
identity is the name (`alb_name` / `target_group_name`). After an out-of-band
recreation, a normal `terraform apply` creates fresh resources and reattaches
the ECS service; there is no import ID to update. `aws_setup.sh` uses the same
names and discovers the resources on every run.

The ALB's two Elastic IPs (`webapp-cicd-loadbalancer-az1` / `-az2`) are
service-managed addresses that AWS allocates automatically for the ALB's public
subnets. They are not standalone `aws_eip` resources and are deliberately not
imported here: they follow the load balancer's lifecycle.

## If you created the database by hand

If you followed `../database/README.md` or `../secrets-manager/README.md`
instead of Terraform, those resources already exist. `terraform apply` would
then fail with "already exists", so import them into state first. Back the state
up before you start:

```bash
cp terraform.tfstate terraform.tfstate.bak

export AWS_PROFILE=assetsync-sso
export SECRET_ARN=$(aws secretsmanager describe-secret \
  --secret-id webapp-cicd/database --query ARN --output text)
export SECRET_VERSION=$(aws secretsmanager list-secret-version-ids \
  --secret-id webapp-cicd/database \
  --query 'Versions[?VersionStages[0]==`AWSCURRENT`].VersionId' --output text)

terraform import aws_db_subnet_group.webapp webapp-cicd-db-subnet-group
terraform import aws_security_group.database sg-06c638daf9edbc1a0
terraform import aws_security_group_rule.database_from_webapp \
  sg-06c638daf9edbc1a0_ingress_tcp_5432_5432_sg-0fceddfefa122f5a2
terraform import aws_db_instance.webapp webapp-cicd-db
terraform import aws_secretsmanager_secret.database "$SECRET_ARN"
terraform import aws_secretsmanager_secret_version.database "$SECRET_ARN|$SECRET_VERSION"
terraform import aws_iam_role_policy.execution_secrets \
  ecsTaskExecutionRole-webapp-cicd-cluster:ecsTaskExecutionRole-webapp-cicd-cluster-secrets
terraform import aws_iam_user_policy.github_secrets \
  github-actions-user:github-actions-secrets
```

Replace the security group IDs with the ones in your account if they differ.

`random_password.db` cannot be imported (it has no remote identity), so after
the imports the plan shows **1 to add** (the generated password) and **2 to
change** (the instance password and the secret version). Applying that rotates
the database password once and rewrites the secret, which is what keeps RDS and
Secrets Manager in sync. Running tasks keep the old password until the next
deployment, so redeploy straight after:

```bash
terraform apply
cd ..
gh workflow run deploy-aws.yml   # or push to main
```

If you would rather not rotate, keep the manual resources and remove the
database and secret from the Terraform configuration instead — but then only one
of the two paths may be used from that point on.

## AWS credentials

The `/home/ubuntu` EC2 instance role (`ec2-ssm-role`) is read-only and can run
`init`, `fmt`, `validate`, and `plan`. `apply` and `destroy` need the SSO admin
session:

```bash
aws sso login --profile assetsync-sso
export AWS_PROFILE=assetsync-sso
```

Use `run-with-sso.sh` from `../../project-1-infrastructure` when working through
the server's temporary credentials, as described there.

## Ownership after adoption

The GitHub Actions deploy job still registers new task definition revisions and
points the ECS service at them. To avoid fighting that workflow, the service
has `ignore_changes = [task_definition]` and the task definition has
`ignore_changes = [container_definitions]`. Terraform owns the service (including
its target group attachment), the ALB/listener, networking, desired count,
security group, cluster, lifecycle policy, autoscaling policy, and supporting
resources; CI owns application revisions and images. Terraform tracks only the
revision listed in `imports.tf`; revisions registered by CI after adoption stay
outside state, so `terraform destroy` will not deregister them.

`terraform output app_url` prints the stable `http://<alb-dns>/` address. The
ALB health check uses `GET /` with a 200 response expected.

The IAM access key for `github-actions-user` is deliberately not managed here.
Its secret can only be read when it is created, so Terraform cannot import the
existing key without replacing it. Rotate keys manually and update the GitHub
repository secrets (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`).

## Database and secret

`database.tf` creates:

- `aws_db_subnet_group.webapp` in the private subnets
- `aws_security_group.database` + an ingress rule for `5432` from the webapp SG
- `aws_db_instance.webapp` (PostgreSQL 16, `db.t4g.micro`, 20 GiB gp3,
  encrypted, single-AZ, not publicly accessible)

`secrets.tf` creates the secret `webapp-cicd/database`, its JSON version, the
execution-role inline policy (`secretsmanager:GetSecretValue`), and a narrow
`DescribeSecret` policy for the GitHub Actions user.

`random_password.db` generates the password once. It lives in Terraform state,
so state is now as sensitive as the secret itself.

The `secrets` block in `ecs.tf` documents the intended task definition, but
`ignore_changes = [container_definitions]` means Terraform does not push it to
the CI-owned revisions. The deploy workflow injects the same block on every
deploy (`.github/workflows/deploy-aws.yml`), and the manual equivalent is in
`../secrets-manager/README.md`.

Useful outputs:

```bash
terraform output db_address
terraform output db_port
terraform output db_name
terraform output db_secret_arn
terraform output db_security_group_id
```

Tuning knobs are in `variables.tf`: `db_instance_class`, `db_multi_az`,
`db_backup_retention_period`, `db_deletion_protection`, and
`db_skip_final_snapshot` (default `true` so `destroy` does not leave a snapshot
that blocks the next apply).

## State and cleanup

State is local by default. Keep `terraform.tfstate` private and back it up; for
shared/production use, configure an S3 backend with locking instead. The state
contains the generated database password, so treat it like a credential.

`terraform destroy` removes the stack, including the ECR images
(`force_delete = true`), the IAM user (`force_destroy = true`, which deletes its
access keys), the RDS instance, and the secret. That invalidates the secrets
currently stored in GitHub.
