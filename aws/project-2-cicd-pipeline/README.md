# Project 2: Automated Deployment Pipeline (AWS)

A small Express app that is tested, containerized, pushed to Amazon ECR, and
deployed to Amazon ECS Fargate by GitHub Actions.

> This project lives inside the `side-devops-projects` monorepo. The app is in
> `aws/project-2-cicd-pipeline/`; the workflow that deploys it is at the
> repository root in `.github/workflows/deploy-aws.yml`.

---

## 🌐 What This Creates

* An Express status dashboard with health and version endpoints
* A Docker image based on `node:24-alpine`
* An Amazon ECR repository with image scanning on push and a lifecycle policy
  that keeps the 1 most recent tagged image and 1 untagged image
* An ECS Fargate cluster and service running one task
* An internet-facing Application Load Balancer on port 80, one target group, and
  a stable app URL in the form `http://<alb-dns-name>/`
* CloudWatch logging for the container
* An RDS for PostgreSQL database in the shared VPC's private subnets
* The database connection details in Secrets Manager, injected into the task at
  start-up (no credentials in the image or repository)
* A GitHub Actions pipeline that tests, builds, pushes, and deploys on pushes
  to `main` that touch this project

The setup script and Terraform both create the ALB stack. AWS allocates two
service-managed Elastic IPs for the ALB (one per public subnet); they are owned
by the load balancer and are not separate resources. Tasks also keep public IPs,
so direct access on port `3001` still works, but the ALB DNS name is the stable
URL to use. There is no custom domain. ECS Fargate, ECR, the ALB, RDS, and
Secrets Manager can incur small charges while the stack is running; use the
cleanup section when finished.

---

## 📁 Repository Layout

```text
side-devops-projects/
├── .github/
│   └── workflows/
│       └── deploy-aws.yml          # CI/CD workflow for this project
└── aws/
    └── project-2-cicd-pipeline/
        ├── app.js                  # Express app, middleware, and routes
        ├── db.js                   # PostgreSQL pool and health check
        ├── server.js               # Listener, PORT validation, shutdown
        ├── test/
        │   ├── app.test.js         # Route, header, and response tests
        │   ├── db.test.js          # Pool config, health, and error paths
        │   ├── server.test.js      # PORT validation tests
        │   └── shutdown.test.js    # SIGTERM shutdown + in-flight drain tests
        ├── database/               # RDS PostgreSQL manual + Terraform notes
        │   └── README.md           # Step-by-step database walkthrough
        ├── secrets-manager/        # Secrets Manager manual + rotation notes
        │   └── README.md           # Step-by-step secret walkthrough
        ├── Dockerfile              # node:24-alpine image
        ├── .dockerignore
        ├── package.json
        ├── package-lock.json
        ├── aws-script/             # Bootstrap scripts
        │   ├── aws_setup.sh        # Creates the AWS infrastructure
        │   └── README.md           # Setup script usage and behavior
        ├── terraform/              # IaC that adopts the deployed AWS stack
        │   ├── main.tf             # Provider, identity, ECS cluster
        │   ├── network.tf          # Existing VPC and public subnets
        │   ├── security.tf         # Ports 80 (ALB) and 3001 (task) security group
        │   ├── alb.tf              # ALB, target group, and HTTP listener
        │   ├── ecr.tf              # Image repository and lifecycle policy
        │   ├── ecs.tf              # Task definition and service
        │   ├── iam.tf              # Execution role and GitHub Actions user
        │   ├── database.tf         # RDS instance, subnet group, DB security group
        │   ├── secrets.tf          # Secret, secret version, and IAM read policy
        │   ├── logs.tf             # CloudWatch log group
        │   ├── imports.tf          # Adopt the resources created by aws_setup.sh
        │   ├── variables.tf
        │   ├── outputs.tf
        │   └── README.md           # Terraform usage and ownership notes
        └── README.md
```

Push and pull-request runs are filtered to changes under
`aws/project-2-cicd-pipeline/` (or the workflow file itself). Changes to other
projects in the monorepo do not trigger this pipeline. A manual
`workflow_dispatch` run can still be started from the Actions tab.

---

## 🛠️ Prerequisites

* [Node.js](https://nodejs.org/) 18 or newer (CI uses Node 18; the Docker image
  uses Node 24)
* [Docker](https://www.docker.com/products/docker-desktop)
* [AWS CLI](https://aws.amazon.com/cli/) v2, configured with credentials
* [`jq`](https://jqlang.github.io/jq/) — `aws_setup.sh` and the manual database
  walkthrough use it to build JSON
* `openssl` — generates the database password in the manual walkthrough
* [Git](https://git-scm.com/)
* A GitHub account and an AWS account

The AWS identity running `aws_setup.sh` needs permission to manage ECR, ECS,
IAM, EC2 networking (VPCs, subnets, and security groups), and CloudWatch Logs.
For a throwaway learning account, `AdministratorAccess` is the simplest option.

---

## ✅ Step 1: Run Locally

From `aws/project-2-cicd-pipeline/`:

```bash
npm install
npm start
```

Then open:

| URL | Purpose |
| --- | --- |
| <http://localhost:3001> | HTML status dashboard |
| <http://localhost:3001/health> | JSON health probe |
| <http://localhost:3001/api/info> | Runtime details |
| <http://localhost:3001/api/version> | App name, version, environment |

Run the test suite with:

```bash
npm test
```

`npm test` uses the built-in Node.js test runner (`node --test`) and Supertest.
The route tests cover every route, the 404 fallback, security headers, request
ID handling, and invalid `PORT` values. They import the Express app directly, so
no port is opened for those tests. Two integration tests spawn the real server:
one verifies that `SIGTERM` logs the shutdown, exits with code `0`, and stops
listening; the other starts a request against a test-only slow endpoint, sends
`SIGTERM` while that request is still in flight, and verifies that the response
finishes before the process exits.

To run the same suite with coverage:

```bash
npm run test:coverage
```

Coverage is collected with [c8](https://github.com/bcoe/c8) and written to
`coverage/` as a browsable HTML report plus `lcov.info`. The CI test job prints
the coverage summary to the workflow run summary and uploads the full report as
the downloadable `coverage-report` artifact. It also fails the job if coverage
drops below the enforced thresholds: 96% statements/lines, 76% branches, and
100% functions. Run `npm run coverage:check` to apply the same check locally
after a coverage run.

---

## ✅ Step 2: Build and Run the Docker Image

```bash
docker build -t my-webapp .
docker run --rm -p 3001:3001 -e ENVIRONMENT=local my-webapp
```

Visit <http://localhost:3001> or check the health endpoint:

```bash
curl http://localhost:3001/health
```

The image uses `npm ci --omit=dev`, so only production dependencies are
installed. `.dockerignore` keeps `node_modules`, `.git`, logs, the README, and
the setup script out of the build context.

> **Building on an ARM machine** (Apple Silicon, Graviton EC2): the Fargate task
> defaults to `X86_64`, so a plain `docker build` produces an image that exits
> with code `255` and "exec format error". Build for the task's architecture:
>
> ```bash
> docker build --platform linux/amd64 -t my-webapp .
> ```
>
> Docker Desktop does this automatically; on Linux you may need
> `docker run --privileged --rm tonistiigi/binfmt --install amd64` first.

---

## ✅ Step 3: Create the AWS Infrastructure

From the project root (`aws/project-2-cicd-pipeline/`):

```bash
aws configure
aws sts get-caller-identity
chmod +x aws-script/aws_setup.sh
./aws-script/aws_setup.sh
```

The script defaults to `af-south-1` and the existing `projects-vpc`. It creates
or reuses the following resources:

| Resource | Default name |
| --- | --- |
| ECR repository | `my-webapp` |
| ECS cluster | `webapp-cicd-cluster` |
| ECS service | `webapp-cicd-service` |
| ECS task definition family | `webapp-cicd-task` |
| CloudWatch log group | `/ecs/webapp-cicd-task` |
| Security group | `webapp-cicd-sg` (inbound TCP `3001` from `0.0.0.0/0`) |
| ECS execution role | `ecsTaskExecutionRole-webapp-cicd-cluster` |
| GitHub Actions IAM user | `github-actions-user` |

The script is designed to be re-runnable: existing resources are detected and
reused. Note that it registers a new task definition revision each time it runs,
and it creates new access keys only if the IAM user has fewer than two. It does
**not** create the database or the Secrets Manager secret; those are added in
[Step 7](#-step-7-add-the-database-and-secrets) or with Terraform.

### VPC and subnet behavior

* It looks for a VPC tagged `Name=projects-vpc`.
* If that VPC is not found, it falls back to the account's default VPC.
* It prefers subnets tagged `projects-vpc-subnet-public*`; if none exist, it
  uses every subnet in the selected VPC.
* The service is created with `assignPublicIp=ENABLED` so the task can be
  reached directly on port `3001`.

Override any of the defaults with environment variables, still from the project
root:

```bash
AWS_REGION=af-south-1 \
VPC_NAME=projects-vpc \
CLUSTER_NAME=webapp-cicd-cluster \
SERVICE_NAME=webapp-cicd-service \
TASK_FAMILY=webapp-cicd-task \
ECR_REPOSITORY=my-webapp \
GITHUB_USER_NAME=github-actions-user \
./aws-script/aws_setup.sh
```

At the end, the script prints the values to use as GitHub secrets. See
[`aws-script/README.md`](aws-script/README.md) for a detailed walkthrough of
the script and its re-run behavior.

> The initial task definition uses the placeholder image `nginx:latest`. The
> service will not run your app until the first successful pipeline deployment
> replaces that image.

### Managing the stack with Terraform

The `terraform/` directory codifies the same resources and contains import
blocks that adopt the currently deployed stack instead of recreating it:

```bash
cd terraform
terraform init
terraform plan
terraform apply
```

`plan` should show **imports only, 0 to add, 0 to change, 0 to destroy**. It
adopts the live task definition revision (`:25`) and the autoscaling target/policy
along with the original stack; the ALB, target group, and listener are
intentionally not imported. Because the ALB is deleted and recreated regularly,
those resources are identified only by stable names — after a recreation,
`terraform apply` (or a re-run of `aws_setup.sh`) rebuilds them without needing
new ARNs. The configuration looks up the existing `projects-vpc` and public
subnets as data sources; it does not create networking. `terraform output
app_url` prints the current ALB URL.

Terraform and the CI workflow share ownership: the deploy job still registers
new task definition revisions, so the service ignores `task_definition`
changes. The IAM access key stays in GitHub secrets and is not managed by
Terraform. See [`terraform/README.md`](terraform/README.md) for details.

---

## ✅ Step 4: Add GitHub Repository Secrets

Go to **Settings → Secrets and variables → Actions** and add:

| Secret | Required | Default used by the workflow | Purpose |
| --- | --- | --- | --- |
| `AWS_ACCESS_KEY_ID` | Yes | — | GitHub Actions AWS access key |
| `AWS_SECRET_ACCESS_KEY` | Yes | — | GitHub Actions AWS secret key |
| `AWS_REGION` | No | `af-south-1` | AWS region |
| `ECR_REPOSITORY` | No | `my-webapp` | ECR repository name |
| `ECS_CLUSTER` | No | `webapp-cicd-cluster` | ECS cluster name |
| `ECS_SERVICE` | No | `webapp-cicd-service` | ECS service name |
| `ECS_TASK_DEFINITION` | No | `webapp-cicd-task` | ECS task definition family |

The setup script also prints `ECR_REGISTRY`. The workflow does not use that
value as a secret: it gets the registry from the
`aws-actions/amazon-ecr-login` action.

If you changed any names while running `aws_setup.sh`, set the matching secrets
so the workflow updates the correct resources. Secret names are case-sensitive.

---

## ✅ Step 5: Push and Deploy

Run these commands from the **repository root** (the directory containing
`.github/`), not from inside the project folder:

```bash
git add aws/project-2-cicd-pipeline
git commit -m "Update AWS CI/CD project"
git push origin main
```

What happens next:

* A push to `main` that touches `aws/project-2-cicd-pipeline/**` triggers the
  workflow.
* A pull request runs the **Test Application** job only.
* `workflow_dispatch` allows a manual run from the **Actions** tab.
* The **Deploy to AWS ECS** job runs only from `main`.

---

## 📊 What the Pipeline Does

### Test Application job

1. Checks out the repository.
2. Sets up Node.js 18 with npm caching.
3. Runs `npm ci`.
4. Runs `npm run test:coverage` (the `node:test` + Supertest suite, measured by
   c8).
5. Runs `npm run coverage:check`, failing the job if coverage falls below 96%
   statements/lines, 76% branches, or 100% functions.
6. Prints the coverage summary to the run summary and uploads the full HTML and
   `lcov` report as the `coverage-report` artifact.
7. Builds the Docker image to verify the `Dockerfile`.

### Deploy to AWS ECS job

Runs only after the test job succeeds and only on `main`:

1. Validates that the required AWS secrets are present.
2. Configures AWS credentials.
3. Logs in to Amazon ECR.
4. Builds and pushes one image tag: the Git commit SHA. There is no mutable
   `latest` tag, so the newest tagged image is always the one just deployed.
5. Downloads the current ECS task definition.
6. Replaces the `webapp` container image with the new image.
7. Deploys the new task definition to the ECS service and waits for stability.
8. Looks up the task's public IP and prints the direct-access URL, health URL,
   and CloudWatch console link in the job log. The stable ALB URL is available
   separately (see Step 6).

Look for output like:

```text
🚀 Deployment successful!
📱 Your app is live at: http://<public-ip>:3001
🏥 Health check: http://<public-ip>:3001/health
📊 API endpoint: http://<public-ip>:3001/api/info
```

---

## ✅ Step 6: Open the Deployed App

The stable URL is the ALB DNS name (port `80`). Find it with either option:

```bash
# From Terraform (after adoption):
cd terraform && terraform output app_url

# Or with the AWS CLI:
aws elbv2 describe-load-balancers --region af-south-1 \
  --names webapp-cicd-loadbalancer \
  --query 'LoadBalancers[0].DNSName' --output text
```

Then open `http://<alb-dns>/`, `http://<alb-dns>/health`,
`http://<alb-dns>/api/info`, or `http://<alb-dns>/api/version`.

The workflow still prints the task's direct URL on port `3001` as a convenience.
To find the current public IP yourself:

```bash
CLUSTER=webapp-cicd-cluster
SERVICE=webapp-cicd-service
REGION=af-south-1

TASK_ARN=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" \
  --region "$REGION" --query 'taskArns[0]' --output text)

ENI=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --region "$REGION" \
  --query 'tasks[0].attachments[0].details[?name==`networkInterfaceId`].value' \
  --output text)

aws ec2 describe-network-interfaces --network-interface-ids "$ENI" \
  --region "$REGION" --query 'NetworkInterfaces[0].Association.PublicIp' \
  --output text
```

That task IP changes whenever ECS replaces the task; use the ALB DNS name above
for anything that needs a stable URL (a Route 53 record can be added later).

### Application endpoints

| Route | Response |
| --- | --- |
| `GET /` | HTML status dashboard (version, environment, hostname, Node version, uptime, start time) |
| `GET /health` | JSON health payload with status, uptime, version, environment, and time |
| `GET /api/info` | JSON runtime details (app, version, environment, hostname, Node version, uptime, start time, timestamp) |
| `GET /api/version` | JSON app name, version, and environment |
| `GET /api/db` | Read-only PostgreSQL round-trip (`version()`, `current_database()`, `now()`); `503` when no DB is configured |
| `GET /favicon.ico` | Empty `204` response |
| Anything else | JSON `404` listing the valid routes |

All responses include basic hardening headers (`X-Content-Type-Options`,
`X-Frame-Options`, `Referrer-Policy`, a restrictive `Content-Security-Policy`)
and `Cache-Control: no-store`.

### Application behavior

The service reads these environment variables:

| Variable | Default | Notes |
| --- | --- | --- |
| `PORT` | `3001` | Must be an integer from `1` to `65535`; invalid values exit immediately |
| `HOST` | `0.0.0.0` | Bind address; `0.0.0.0` is required inside a container |
| `ENVIRONMENT` | `development` | Displayed on the dashboard and in the API responses; the ECS task definition sets it to `production` |
| `PGHOST` | none | RDS endpoint, injected from Secrets Manager |
| `PGPORT` | `5432` | PostgreSQL port, injected from Secrets Manager |
| `PGUSER` | none | Database user, injected from Secrets Manager |
| `PGPASSWORD` | none | Database password, injected from Secrets Manager |
| `PGDATABASE` | none | Database name, injected from Secrets Manager |
| `PGSSLMODE` | none | `require` enables TLS without CA verification; `verify-full` verifies it |

Other behavior:

* `app.js` builds the Express app without startup side effects; `server.js`
  owns the listener, `PORT` validation, keep-alive settings, and graceful
  shutdown. That split lets tests import the app without opening a port.
* Logs one line per request to stdout (method, path, status, duration, client
  IP, request ID). CloudWatch captures these in `/ecs/webapp-cicd-task`.
* Accepts or generates an `X-Request-Id` and returns it in the response header.
* Shuts down gracefully on `SIGTERM` and `SIGINT`: stops accepting connections,
  drains in-flight requests, and forces exit after 10 seconds.
* Registers `/__test/slow?delay=<ms>` only when `ENVIRONMENT=test`. It flushes
  response headers immediately, then delays the body so the shutdown test can
  prove an in-flight request completes. It returns 404 in production.
* Keeps idle connections open slightly longer than the typical 60-second load
  balancer timeout (`keepAliveTimeout` 65s, `headersTimeout` 66s).
* Connects to PostgreSQL with a lazy `pg` pool. When the `PG*` variables are
  absent (local runs and tests), `/health` reports
  `"database": {"status": "not-configured"}` and stays healthy. When they are
  present, health fails with `503` if the database is unreachable.
* Closes the database pool during graceful shutdown.

---

## ✅ Step 7: Add the Database and Secrets

The database and its credentials are new infrastructure (the ECS/ALB stack was
created by hand first). Two guides cover the same resources, one manual and one
with Terraform:

* [`database/README.md`](database/README.md) — RDS PostgreSQL, private subnet
  group, DB security group, connection verification, cleanup.
* [`secrets-manager/README.md`](secrets-manager/README.md) — secret JSON shape,
  IAM permissions, task-definition wiring, rotation, troubleshooting.

### Provision with Terraform

```bash
cd terraform
export AWS_PROFILE=assetsync-sso
terraform plan      # expect the database, secret, IAM, and ALB changes
terraform apply
```

The apply creates:

* `webapp-cicd-db` — PostgreSQL 16, `db.t4g.micro`, 20 GiB gp3, encrypted,
  single-AZ, 7-day backups, not publicly accessible
* `webapp-cicd-db-subnet-group` — the two private subnets
* `webapp-cicd-db-sg` — inbound `5432` only from `webapp-cicd-sg`
* `webapp-cicd/database` — the connection JSON in Secrets Manager
* Execution-role and GitHub Actions policies for reading/describing the secret

Then deploy so tasks receive the secret. Run the workflow (push to `main`, or
**Actions → Deploy to AWS ECS → Run workflow**); it registers a new
task-definition revision with the `secrets` block and updates the service.

`aws ecs update-service --force-new-deployment` alone only restarts the
**existing** revision and does not add the secret references. For a manual
registration without CI, follow step 4 in
[`secrets-manager/README.md`](secrets-manager/README.md#4-wire-it-into-the-task-definition).

### Verify

```bash
export APP_URL=$(aws elbv2 describe-load-balancers --region af-south-1 \
  --names webapp-cicd-loadbalancer \
  --query 'LoadBalancers[0].DNSName' --output text)

curl -s "http://$APP_URL/health" | jq '.database'
curl -s "http://$APP_URL/api/db" | jq
```

`/health` should show `"status": "up"` and `/api/db` should return the
PostgreSQL version and the `webapp` database name.

> The deploy workflow injects the `secrets` block into every task-definition
> revision it registers, so the references survive future deploys. Set the
> optional `DB_SECRET_NAME` repository secret only if you rename the secret.

---

## 🔁 Making Changes

```bash
git add aws/project-2-cicd-pipeline
git commit -m "Update dashboard text"
git push origin main
```

GitHub Actions redeploys automatically. A deployment usually takes a few
minutes because the workflow waits for the ECS service to stabilize.

---

## 🧱 AWS Components

* **Amazon ECR** — stores the Docker images, scans them on push, and expires
  old images with a lifecycle policy (1 tagged, 1 untagged).
* **Amazon ECS Fargate** — runs the service on serverless compute
  (`awsvpc` networking, `256` CPU units, `512` MiB memory, one task).
* **CloudWatch Logs** — captures container stdout in `/ecs/webapp-cicd-task`.
* **Amazon RDS for PostgreSQL** — private `db.t4g.micro` instance in the shared
  VPC's private subnets, reachable only from the task security group.
* **AWS Secrets Manager** — stores the database connection JSON as
  `webapp-cicd/database`; ECS injects individual keys as `PG*` variables.
* **IAM** — an ECS task execution role for pulling images, writing logs, and
  reading the secret, and a GitHub Actions user with ECS, ECR, and
  `DescribeSecret` permissions.
* **EC2 security groups** — `webapp-cicd-sg` allows inbound TCP `80`/`3001`;
  `webapp-cicd-db-sg` allows `5432` only from `webapp-cicd-sg`.
* **Existing VPC/subnets** — the script reuses networking rather than creating
  a new VPC; the database uses the private subnets.
* **Terraform** — codifies the same resources in `terraform/` and can adopt the
  live stack with import blocks for day-two management. The database and secret
  are new resources, so they are created rather than imported.

---

## 🔧 Troubleshooting

### Local issues

* **`npm install` fails**

  ```bash
  npm cache clean --force
  rm -rf node_modules package-lock.json
  npm install
  ```

* **Port 3001 is already in use**

  ```bash
  lsof -ti :3001 | xargs kill -9
  PORT=3002 npm start
  ```

* **Docker build fails** — make sure you are in
  `aws/project-2-cicd-pipeline/`, where the `Dockerfile` lives.

### AWS setup issues

* **`jq: command not found`** — install `jq`; the setup script needs it to read
  the access key output.
* **AWS CLI is not configured**

  ```bash
  aws configure
  aws sts get-caller-identity
  ```

* **`AccessDenied` during setup** — the identity needs permissions for ECR,
  ECS, IAM, EC2 networking, and CloudWatch Logs.
* **No VPC found** — create a VPC tagged `projects-vpc`, or pass
  `VPC_NAME=<existing-vpc>`.
* **Access key creation fails** — an IAM user can have at most two access keys.
  Delete an old key or reuse an existing one.
* **Script fails unexpectedly** — rerun with shell tracing:

  ```bash
  bash -x aws-script/aws_setup.sh
  ```

### GitHub Actions issues

* **Workflow does not run**
  * Confirm the push is to `main`.
  * Confirm the change is under `aws/project-2-cicd-pipeline/` or modifies
    `.github/workflows/deploy-aws.yml`.
  * Check that Actions are enabled for the repository.
* **Authentication fails** — recheck `AWS_ACCESS_KEY_ID` and
  `AWS_SECRET_ACCESS_KEY`; secret names are case-sensitive.
* **ECR push fails** — confirm the repository exists and the IAM user has ECR
  permissions.
* **Deploy job skipped** — the deploy job only runs on `main` after the test
  job succeeds.

### Deployment issues

* **ECS service is not updating** — check the service events and the task's
  CloudWatch logs.
* **Task stops immediately** — inspect `/ecs/webapp-cicd-task`; common causes
  are a bad `PORT`, a missing execution role permission, or an image pull
  failure.
* **Cannot reach the app**
  * Wait for the service to finish stabilizing.
  * Confirm the task is running and has a public IP.
  * Confirm the security group allows TCP `3001`.
  * Re-read the latest public IP from the workflow log; it changes after a
    deployment.
* **Container restarts repeatedly** — verify the app listens on `0.0.0.0` and
  on the port expected by the task definition.

---

## 📈 Advanced Usage

### Runtime environment variables

Locally:

```bash
PORT=8080 ENVIRONMENT=staging npm start
```

With Docker:

```bash
docker run --rm -p 8080:8080 -e PORT=8080 -e ENVIRONMENT=staging my-webapp
```

For ECS, add the same names to the container's `environment` array in the task
definition.

### Separate staging and production resources

Override all resource names so the environments do not share state:

```bash
AWS_REGION=af-south-1 \
VPC_NAME=projects-vpc \
CLUSTER_NAME=webapp-staging-cluster \
SERVICE_NAME=webapp-staging-service \
TASK_FAMILY=webapp-staging-task \
ECR_REPOSITORY=my-webapp-staging \
GITHUB_USER_NAME=github-actions-staging \
./aws-script/aws_setup.sh
```

Two limitations to be aware of:

* The security group name is hardcoded as `webapp-cicd-sg`; two environments in
  the same VPC will reuse the same security group.
* The workflow has a single set of secret values, so running staging and
  production from the same repository requires separate workflows or
  environment-specific configuration.

### Monitoring

CloudWatch Logs is configured by the setup script and Terraform. Application
Auto Scaling also created two target-tracking alarms for the service:

| Alarm | Metric | Threshold |
| --- | --- | --- |
| `...AlarmHigh...` | ECS `CPUUtilization` (service average) | `> 30%` for 3 × 60s |
| `...AlarmLow...` | ECS `CPUUtilization` (service average) | `< 27%` for 15 × 60s |

These are **service-level** metrics aggregated across the tasks, not metrics
from an EC2 host (the service is Fargate). The auto-generated dashboard
`TargetTrackingwebapp-cicd` currently plots the scale-in alarm only. Add ALB
(`HTTPCode_ELB_5XX_Count`, `TargetResponseTime`) and RDS
(`DatabaseConnections`, `FreeStorageSpace`) alarms if you want broader coverage.

---

## 🧹 Clean Up Resources

Set the names you used, then run the commands from top to bottom:

```bash
REGION=af-south-1
CLUSTER=webapp-cicd-cluster
SERVICE=webapp-cicd-service
TASK_FAMILY=webapp-cicd-task
ECR_REPO=my-webapp
LOG_GROUP=/ecs/webapp-cicd-task
SG_NAME=webapp-cicd-sg
DB_IDENTIFIER=webapp-cicd-db
DB_SG_NAME=webapp-cicd-db-sg
DB_SUBNET_GROUP=webapp-cicd-db-subnet-group
DB_SECRET=webapp-cicd/database
EXEC_ROLE=ecsTaskExecutionRole-webapp-cicd-cluster
GH_USER=github-actions-user

# Stop and delete the ECS service and cluster
aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" \
  --desired-count 0 --region "$REGION"
aws ecs delete-service --cluster "$CLUSTER" --service "$SERVICE" \
  --force --region "$REGION"
aws ecs wait services-inactive --cluster "$CLUSTER" --services "$SERVICE" \
  --region "$REGION"
aws ecs delete-cluster --cluster "$CLUSTER" --region "$REGION"

# Delete the database, its secret, and its network objects
aws rds delete-db-instance --db-instance-identifier "$DB_IDENTIFIER" \
  --skip-final-snapshot --delete-automated-backups --region "$REGION"
aws rds wait db-instance-deleted \
  --db-instance-identifier "$DB_IDENTIFIER" --region "$REGION"
aws secretsmanager delete-secret --secret-id "$DB_SECRET" \
  --force-delete-without-recovery --region "$REGION"
DB_SG_ID=$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=group-name,Values=$DB_SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)
aws ec2 delete-security-group --group-id "$DB_SG_ID" --region "$REGION"
aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP" \
  --region "$REGION"

# Deregister the task definition revisions
aws ecs list-task-definitions --family-prefix "$TASK_FAMILY" \
  --region "$REGION" --query 'taskDefinitionArns[]' --output text \
  | xargs -r -n1 aws ecs deregister-task-definition --region "$REGION" \
      --task-definition

# Delete the ECR repository and log group
aws ecr delete-repository --repository-name "$ECR_REPO" \
  --force --region "$REGION"
aws logs delete-log-group --log-group-name "$LOG_GROUP" --region "$REGION"

# Delete the security group after the task's network interface is gone
SG_ID=$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=group-name,Values=$SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)
aws ec2 delete-security-group --group-id "$SG_ID" --region "$REGION"

# Delete the GitHub Actions IAM user and its access keys
aws iam list-access-keys --user-name "$GH_USER" \
  --query 'AccessKeyMetadata[].AccessKeyId' --output text \
  | xargs -r -n1 aws iam delete-access-key --user-name "$GH_USER" \
      --access-key-id
aws iam detach-user-policy --user-name "$GH_USER" \
  --policy-arn arn:aws:iam::aws:policy/AmazonECS_FullAccess
aws iam detach-user-policy --user-name "$GH_USER" \
  --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess
aws iam delete-user-policy --user-name "$GH_USER" \
  --policy-name github-actions-secrets
aws iam delete-user --user-name "$GH_USER"

# Delete the ECS task execution role
aws iam delete-role-policy --role-name "$EXEC_ROLE" \
  --policy-name "${EXEC_ROLE}-secrets"
aws iam detach-role-policy --role-name "$EXEC_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam delete-role --role-name "$EXEC_ROLE"
```

Task definitions cannot be deleted, only deregistered. If the security group
deletion fails, wait a minute for the task's network interface to be released
and try again.

---

## 🌟 What You Learned

* Building a small Node.js/Express service with health and info endpoints
* Separating app creation from server startup so the app is testable
* Testing Express routes with `node:test` and Supertest
* Testing process signals, graceful shutdown, and in-flight request draining
  with a spawned server
* Containerizing an app with a cached, production-only dependency install
* Creating ECR, ECS Fargate, IAM, security group, and CloudWatch resources
  with a shell script
* Writing a GitHub Actions workflow with separate test and deploy jobs
* Passing an image tag through the pipeline and rendering an ECS task
  definition
* Reading application logs and troubleshooting an ECS deployment
* Codifying the live stack with Terraform import blocks and managing ECR image
  retention with a lifecycle policy
* Provisioning RDS PostgreSQL in private subnets and keeping it off the public
  internet
* Injecting Secrets Manager values into an ECS task without baking credentials
  into the image
* Adding a database health check and a read-only round-trip endpoint, with
  tests for the configured, unconfigured, and failing paths

## 🚀 Next Steps

* ~~Replace the placeholder `npm test` script with real tests~~ ✅ Complete
* ~~Add test coverage reporting to the CI test job~~ ✅ Complete
* ~~Set a minimum coverage percentage threshold in the CI test job once the current baseline is established~~ ✅ Complete
* ~~Add an integration test for graceful shutdown on `SIGTERM`~~ ✅ Complete
* ~~Add a slow test endpoint to verify in-flight requests finish draining during `SIGTERM`~~ ✅ Complete
* ~~Add a load test script to drive CPU and verify ECS service autoscaling works~~ ✅ Complete
* ~~Add autoscaling to the ECS service and verify it works with the load test script~~ ✅ Complete
* ~~Add an Application Load Balancer and a stable DNS name~~ ✅ Complete (ALB DNS; no custom domain yet)
* ~~Add lifecycle policies to the ECR repository to clean up old images~~ ✅ Complete
* Try blue/green deployments with CodeDeploy
* ~~Add a database and store connection details in Secrets Manager~~ ✅ Complete
* ~~Add CloudWatch alarms and a dashboard~~ ✅ Complete
* Move on to **Project 3: Kubernetes Orchestration**
