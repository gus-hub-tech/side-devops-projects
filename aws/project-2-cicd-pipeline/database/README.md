# Database (RDS PostgreSQL)

This directory documents the database layer for the CI/CD web app:

- RDS for PostgreSQL (`db.t4g.micro`, 20 GiB gp3, encrypted, single-AZ)
- A DB subnet group in the shared VPC's **private** subnets
- A dedicated security group that accepts `5432` only from `webapp-cicd-sg`
- Connection details stored in Secrets Manager (`webapp-cicd/database`)

The application connects with the `pg` driver in [`../db.js`](../db.js) and
exposes two read-only checks:

| Route | What it proves |
| --- | --- |
| `GET /health` | The task is reachable; `database.status` is `up`, `down`, or `not-configured` |
| `GET /api/db` | A real `SELECT version(), current_database(), now()` round-trip |

> The database is **new infrastructure**. The ECS/ALB/ECR stack was created by
> hand first, but no RDS instance existed when this was written, so there is no
> import block for it. Terraform creates it from scratch.

> **Reading the output.** `create-*` commands usually print JSON, but
> `wait`, `put-role-policy`, `put-user-policy`, and `delete-*` are silent on
> success. Silence is fine: a zero exit code means it worked. Use the
> `describe-*` / `list-*` / `get-secret-value` checks in each step, or run the
> block with `set -euo pipefail` so the first failure stops the walkthrough.
> Captured variables (`DB_SG_ID`, `DB_ENDPOINT`, `SECRET_ARN`, ...) are not
> printed automatically; `echo` them to confirm.

---

## Option A — Terraform (recommended)

From `terraform/`:

```bash
export AWS_PROFILE=assetsync-sso
terraform init
terraform plan      # database, secret, IAM, and possibly the ALB
terraform apply
```

> If the database already exists because you ran this manual guide first, don't
> apply — import instead. See
> [`../terraform/README.md`](../terraform/README.md#if-you-created-the-database-by-hand).

The plan adds the database, subnet group, DB security group, secret, the
execution-role policy, and the GitHub Actions `DescribeSecret` policy. It may
also recreate the ALB if it was deleted out of band (it was at the time of
writing); that is existing behaviour, not part of this change.

Read the connection details afterwards:

```bash
terraform output db_address
terraform output db_port
terraform output db_name
terraform output db_secret_arn
```

> `terraform output app_url` returns the **Terraform-managed** ALB
> (`webapp-cicd-loadbalancer`). If the live ALB was recreated out of band — or
> you have not applied yet — use the live lookup in step 10 instead.

Then deploy so tasks receive the secret: run the GitHub Actions workflow (push
to `main`), or follow step 4 in
[`../secrets-manager/README.md`](../secrets-manager/README.md#4-wire-it-into-the-task-definition)
to register a revision and update the service manually.

`aws ecs update-service --force-new-deployment` alone only restarts the current
revision; it does not add the `secrets` block.

Verify through the ALB:

```bash
curl -s "$(cd terraform && terraform output -raw app_url)/api/db" | jq
curl -s "$(cd terraform && terraform output -raw app_url)/health" | jq '.database'
```

Expected: `{"status":"ok","version":"PostgreSQL 16...","name":"webapp",...}` and
`{"status":"up","latencyMs":...}`.

---

## Option B — Manual, step by step

These commands reproduce exactly what `terraform/database.tf` and
`terraform/secrets.tf` do. Run them from the project root with an admin profile.

### 0. Set variables

```bash
set -euo pipefail

export AWS_PROFILE=assetsync-sso
export REGION=af-south-1

export VPC_NAME=projects-vpc
export DB_IDENTIFIER=webapp-cicd-db
export DB_NAME=webapp
export DB_USER=webapp
export DB_PORT=5432
export DB_SUBNET_GROUP=webapp-cicd-db-subnet-group
export DB_SG_NAME=webapp-cicd-db-sg
export APP_SG_NAME=webapp-cicd-sg
export DB_SECRET_NAME=webapp-cicd/database
export EXEC_ROLE=ecsTaskExecutionRole-webapp-cicd-cluster

export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# Newest PostgreSQL 16.x available in the region (RDS accepts a major version
# for creation, but pinning the minor makes the command deterministic).
export DB_ENGINE_VERSION=$(aws rds describe-db-engine-versions \
  --engine postgres --region "$REGION" \
  --query 'DBEngineVersions[?starts_with(EngineVersion, `16.`)].EngineVersion' \
  --output text | tr '\t' '\n' | sort -V | tail -1)
echo "PostgreSQL version: $DB_ENGINE_VERSION"
```

### 1. Find the VPC, private subnets, and app security group

```bash
export VPC_ID=$(aws ec2 describe-vpcs \
  --filters "Name=tag:Name,Values=$VPC_NAME" \
  --query 'Vpcs[0].VpcId' --output text)

export APP_SG_ID=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$APP_SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)

aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" \
            "Name=tag:Name,Values=${VPC_NAME}-subnet-private*" \
  --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock]' --output table
```

You need at least two private subnets in different AZs. In this account they
are `projects-vpc-subnet-private1-af-south-1a` and `...private2-...-1b`
(`10.0.0.128/28` and `10.0.0.144/28`). Those are small; a single `db.t4g.micro`
fits, but do not add more RDS instances to them.

> The private subnets have **no NAT gateway and no VPC endpoints**. That is fine
> for the database (it only receives traffic), but it matters for Secrets
> Manager rotation — see [`../secrets-manager/README.md`](../secrets-manager/README.md).

### 2. Create the DB subnet group

```bash
PRIVATE_SUBNETS=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" \
            "Name=tag:Name,Values=${VPC_NAME}-subnet-private*" \
  --query 'Subnets[].SubnetId' --output text)

aws rds create-db-subnet-group \
  --db-subnet-group-name "$DB_SUBNET_GROUP" \
  --db-subnet-group-description "Private subnets for the webapp-cicd PostgreSQL instance" \
  --subnet-ids $PRIVATE_SUBNETS \
  --region "$REGION"
```

### 3. Create the DB security group

```bash
export DB_SG_ID=$(aws ec2 create-security-group \
  --group-name "$DB_SG_NAME" \
  --description "PostgreSQL access for the webapp CI/CD tasks" \
  --vpc-id "$VPC_ID" \
  --query GroupId --output text)

echo "DB security group: $DB_SG_ID"

# Only the webapp security group (attached to the tasks) may connect.
aws ec2 authorize-security-group-ingress \
  --group-id "$DB_SG_ID" \
  --protocol tcp --port "$DB_PORT" \
  --source-group "$APP_SG_ID"
```

### 4. Generate the master password

Keep it in the shell only; do not commit it or paste it into a ticket.

```bash
export DB_PASSWORD=$(openssl rand -base64 32 | tr -d '/+=' | cut -c1-32)
printf 'password length: %s\n' "${#DB_PASSWORD}"   # 32, never echo the value
```

### 5. Create the RDS instance

```bash
aws rds create-db-instance \
  --db-instance-identifier "$DB_IDENTIFIER" \
  --db-instance-class db.t4g.micro \
  --engine postgres \
  --engine-version "$DB_ENGINE_VERSION" \
  --allocated-storage 20 \
  --max-allocated-storage 100 \
  --storage-type gp3 \
  --storage-encrypted \
  --db-name "$DB_NAME" \
  --master-username "$DB_USER" \
  --master-user-password "$DB_PASSWORD" \
  --db-subnet-group-name "$DB_SUBNET_GROUP" \
  --vpc-security-group-ids "$DB_SG_ID" \
  --no-publicly-accessible \
  --no-multi-az \
  --backup-retention-period 7 \
  --no-deletion-protection \
  --port "$DB_PORT" \
  --region "$REGION"
```

If `DB_ENGINE_VERSION` is empty, PostgreSQL 16 may not be offered in that
region. List what is available and either adjust the variable or omit
`--engine-version` entirely to take the account default:

```bash
aws rds describe-db-engine-versions --engine postgres \
  --query 'DBEngineVersions[].EngineVersion' --output table | head -20
```

Wait for the instance (5–15 minutes):

```bash
aws rds wait db-instance-available \
  --db-instance-identifier "$DB_IDENTIFIER" --region "$REGION"
```

### 6. Read the endpoint

`create-db-instance` returns while the instance is still `creating`, and at that
point `Endpoint.Address` is `null`. Don't read the endpoint from the create
response — wait first (previous step), then read it here.

```bash
export DB_ENDPOINT=$(aws rds describe-db-instances \
  --db-instance-identifier "$DB_IDENTIFIER" \
  --query 'DBInstances[0].Endpoint.Address' --output text)

echo "$DB_ENDPOINT"   # e.g. webapp-cicd-db.xxxx.af-south-1.rds.amazonaws.com
```

### 7. Store the connection details in Secrets Manager

Build the JSON with `jq` so the password is never written to a file or repo:

```bash
SECRET_JSON=$(jq -n \
  --arg username "$DB_USER" \
  --arg password "$DB_PASSWORD" \
  --arg host "$DB_ENDPOINT" \
  --arg dbname "$DB_NAME" \
  '{username:$username, password:$password, host:$host, port:5432,
    dbname:$dbname, engine:"postgres", sslmode:"require"}')

aws secretsmanager create-secret \
  --name "$DB_SECRET_NAME" \
  --description "Connection details for the webapp-cicd PostgreSQL database" \
  --secret-string "$SECRET_JSON" \
  --region "$REGION"

export SECRET_ARN=$(aws secretsmanager describe-secret \
  --secret-id "$DB_SECRET_NAME" --region "$REGION" \
  --query ARN --output text)

echo "Secret ARN: $SECRET_ARN"
```

Verify without printing the password:

```bash
aws secretsmanager get-secret-value \
  --secret-id "$SECRET_ARN" --region "$REGION" \
  --query SecretString --output text \
  | jq 'del(.password)'
```

Full details, including rotation, are in
[`../secrets-manager/README.md`](../secrets-manager/README.md).

### 8. Let the ECS execution role read the secret

`AmazonECSTaskExecutionRolePolicy` grants ECR and CloudWatch Logs, **not**
Secrets Manager. Add an inline policy:

```bash
EXEC_POLICY=$(jq -n --arg arn "$SECRET_ARN" --arg region "$REGION" '{
  Version: "2012-10-17",
  Statement: [
    {Effect:"Allow", Action:["secretsmanager:GetSecretValue"], Resource:$arn},
    {Effect:"Allow", Action:["kms:Decrypt"], Resource:"*",
     Condition:{StringEquals:{"kms:ViaService":("secretsmanager." + $region + ".amazonaws.com")}}}
  ]
}')

aws iam put-role-policy \
  --role-name "$EXEC_ROLE" \
  --policy-name "${EXEC_ROLE}-secrets" \
  --policy-document "$EXEC_POLICY"
```

The deploy workflow also resolves the secret ARN as the GitHub Actions user
(`describe-secret`), so give that user a narrow `DescribeSecret` policy. It
never reads the password:

```bash
GH_POLICY=$(jq -n --arg arn "$SECRET_ARN" '{
  Version: "2012-10-17",
  Statement: [{Effect:"Allow", Action:["secretsmanager:DescribeSecret"], Resource:$arn}]
}')

aws iam put-user-policy \
  --user-name github-actions-user \
  --policy-name github-actions-secrets \
  --policy-document "$GH_POLICY"
```

### 9. Wire the secret into the task definition

The deploy workflow now injects these references automatically. To do it once by
hand (for example before the next CI deploy), see
[`../secrets-manager/README.md`](../secrets-manager/README.md#4-wire-it-into-the-task-definition).
The resulting block is:

```json
"secrets": [
  {"name": "PGHOST",     "valueFrom": "<secret-arn>:host::"},
  {"name": "PGPORT",     "valueFrom": "<secret-arn>:port::"},
  {"name": "PGUSER",     "valueFrom": "<secret-arn>:username::"},
  {"name": "PGPASSWORD", "valueFrom": "<secret-arn>:password::"},
  {"name": "PGDATABASE", "valueFrom": "<secret-arn>:dbname::"},
  {"name": "PGSSLMODE",  "valueFrom": "<secret-arn>:sslmode::"}
]
```

### 10. Deploy and verify

Step 9 points at the secrets guide, which registers a new task-definition
revision and updates the service. Make sure that has run, then wait and verify:

```bash
aws ecs wait services-stable \
  --cluster webapp-cicd-cluster \
  --services webapp-cicd-service
```

Then check the app through the ALB:

```bash
# The live ALB may be either the Terraform-managed webapp-cicd-loadbalancer or
# webapp-cicd-alb created by aws_setup.sh, so match the shared name prefix.
export APP_URL=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query 'LoadBalancers[?starts_with(LoadBalancerName, `webapp-cicd`)].DNSName' \
  --output text | head -1)

echo "ALB: $APP_URL"
curl -s "http://$APP_URL/health" | jq '.database'
curl -s "http://$APP_URL/api/db" | jq
```

Expected:

```json
{ "status": "up", "latencyMs": 3 }
```

```json
{
  "status": "ok",
  "version": "PostgreSQL 16....",
  "name": "webapp",
  "time": "2026-12-01T..."
}
```

If the task logs `ResourceInitializationError`, see the troubleshooting table in
[`../secrets-manager/README.md`](../secrets-manager/README.md#troubleshooting).

---

## Console walkthrough (if you prefer clicking)

1. **RDS → Create database** → Standard create → PostgreSQL 16 → Free tier /
   `db.t4g.micro`.
2. **Settings:** DB instance identifier `webapp-cicd-db`, master username
   `webapp`, generated or self-managed password.
3. **Instance configuration:** `db.t4g.micro`, 20 GiB gp3, **disable** storage
   autoscaling if you want a fixed bill.
4. **Connectivity:** the shared `projects-vpc`, the **private** subnet group,
   **no public access**, existing VPC security group `webapp-cicd-db-sg`.
   Create that security group first with an inbound rule: PostgreSQL `5432`
   from `webapp-cicd-sg`.
5. **Additional configuration:** initial database name `webapp`, backup
   retention 7 days, encryption enabled.
6. **Create database**, then copy the endpoint.
7. **Secrets Manager → Store a new secret** → Other type of secret → key/value
   pairs (`username`, `password`, `host`, `port`, `dbname`, `engine`,
   `sslmode`) → name `webapp-cicd/database`.
8. **IAM → Roles → `ecsTaskExecutionRole-webapp-cicd-cluster` → Add inline
   policy** with `secretsmanager:GetSecretValue` on the secret ARN and
   `kms:Decrypt` via Secrets Manager.
9. Redeploy the ECS service.

---

## Schema

The app does not require a schema yet — `/api/db` only runs a read-only
`SELECT`. When you add tables, keep the SQL in this directory (for example
`init.sql`) and run it inside the VPC. GitHub-hosted runners cannot reach a
private RDS endpoint.

A convenient option is a one-off ECS task using the same task definition, which
already has the `PG*` variables injected from Secrets Manager. Override the
container command to run a migration script shipped in the image, or add a
temporary `psql` container definition.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `DBInstanceAlreadyExists` | Instance was already created | Use `describe-db-instances`; import it instead of recreating |
| `DBSubnetGroupDoesNotCoverEnoughAZs` | Fewer than two private subnets | Add a second private subnet in another AZ |
| `/api/db` returns `503 Database not configured` | Task has no `PG*` variables | Re-register the task definition with the `secrets` block and redeploy |
| `/health` shows `database.status: "down"` | Wrong credentials or no network path | Check the secret values, DB security group, and task subnets |
| `connect ETIMEDOUT` / `ENOTFOUND` | Task cannot reach RDS | Confirm the DB is in private subnets in the same VPC and `5432` is allowed from `webapp-cicd-sg` |
| `password authentication failed` | Secret and DB password diverged | Rotate the secret (see the secrets guide) or reset the master password |
| `no pg_hba.conf entry ... no encryption` | SSL not enabled | Ensure `PGSSLMODE=require` is injected |
| `ResourceInitializationError: unable to pull secrets` | Execution role lacks permission or KMS access | Re-check the inline policy and `kms:ViaService` condition |
| Task stops right after start | Usually a database/auth error | Read `/ecs/webapp-cicd-task` in CloudWatch Logs |

---

## Cleanup

Delete in this order so dependencies are gone first:

```bash
# 1. Stop the service and remove the DB
aws ecs update-service --cluster webapp-cicd-cluster \
  --service webapp-cicd-service --desired-count 0

aws rds delete-db-instance \
  --db-instance-identifier "$DB_IDENTIFIER" \
  --skip-final-snapshot --delete-automated-backups

aws rds wait db-instance-deleted \
  --db-instance-identifier "$DB_IDENTIFIER"

# 2. Secret (force delete skips the 30-day recovery window)
aws secretsmanager delete-secret \
  --secret-id "$DB_SECRET_NAME" \
  --force-delete-without-recovery

# 3. Network objects
aws ec2 delete-security-group --group-id "$DB_SG_ID"
aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP"
```

With Terraform, `terraform destroy` removes all of the above (the default
`db_skip_final_snapshot = true` keeps cleanup simple). The secret is deleted
immediately, not after the recovery window, because Terraform deletes the
resource.
