# Architecture — Project 2 CI/CD Pipeline (AWS)

End-to-end architecture for the Express application in
`aws/project-2-cicd-pipeline`, deployed in region **`af-south-1`**
(Africa/Cape Town).

The diagrams below describe the **live stack**, verified on **2026-12-01**.
That revision adds the database layer: RDS PostgreSQL in the shared VPC's
private subnets, with its connection details in Secrets Manager and injected
into the task at start-up.

Where the Terraform state and the live account disagree, the live values are
used and the drift is called out in [State drift](#state-drift).

---

## 1. At a glance

| Layer | Service | Live resource |
| --- | --- | --- |
| Source & CI | GitHub Actions | `.github/workflows/deploy-aws.yml` |
| Image registry | Amazon ECR | `my-webapp` |
| Compute | Amazon ECS on Fargate | cluster `webapp-cicd-cluster`, service `webapp-cicd-service` |
| Entry point | Application Load Balancer | `webapp-cicd-alb` (HTTP `:80`) |
| Routing | ALB target group | `webapp-cicd-target-group` (`:3001`, IP targets) |
| Scaling | Application Auto Scaling | CPU target tracking, min `1`, max `3`, target `30%` |
| Logs | CloudWatch Logs | `/ecs/webapp-cicd-task` |
| Database | Amazon RDS for PostgreSQL | `webapp-cicd-db` (`16.16`, `db.t4g.micro`, 20 GiB gp3) |
| Database network | DB subnet group | `webapp-cicd-db-subnet-group` in the two **private** subnets |
| Credentials | AWS Secrets Manager | `webapp-cicd/database` |
| Networking | Shared VPC | `projects-vpc` (`10.0.0.0/24`), two public and two private subnets |
| Deploy identity | IAM user | `github-actions-user` |
| Task identity | IAM role | `ecsTaskExecutionRole-webapp-cicd-cluster` |

Live URL:

```text
http://webapp-cicd-alb-418240204.af-south-1.elb.amazonaws.com/
```

![Project 2 dashboard served by the AWS ALB](image.png)

Verified response at snapshot time:

```text
GET /          -> HTTP 200
GET /health    -> {"status":"healthy","version":"1.0.0","environment":"production",
                   "database":{"status":"up","latencyMs":62},...}
GET /api/info  -> {"app":"my-aws-webapp","version":"1.0.0",...}
GET /api/db    -> {"status":"ok","version":"PostgreSQL 16.16 ...",
                   "name":"webapp","time":"2026-12-01T..."}
```

`/health` returns `503` with `"database":{"status":"down"}` when the pool cannot
reach RDS, and `"database":{"status":"not-configured"}` when the `PG*`
variables are absent (local runs and the test suite).

---

## 2. Architecture diagram

![AWS architecture diagram for Project 2](project2_cicd_aws_architecture_no_account_id.png)

### 2.1 CI/CD and request path

```mermaid
flowchart LR
  subgraph SRC["Source"]
    DEV["Developer"]
    REPO["GitHub repository<br/>main branch"]
  end

  subgraph GHA["GitHub Actions — deploy-aws.yml"]
    TEST["test job<br/>npm ci · tests · coverage gates · docker build"]
    BUILD["deploy job<br/>build & push image"]
    RENDER["render task definition<br/>new commit-SHA image"]
    DEPLOY["update ECS service<br/>wait for stability"]
  end

  ECR[("Amazon ECR<br/>my-webapp")]
  ECS["Amazon ECS Fargate<br/>webapp-cicd-service"]
  ALB["Application Load Balancer<br/>webapp-cicd-alb :80"]
  TG["Target group<br/>webapp-cicd-target-group :3001"]
  CW["CloudWatch Logs<br/>/ecs/webapp-cicd-task"]
  SM["Secrets Manager<br/>webapp-cicd/database"]
  RDS[("Amazon RDS PostgreSQL<br/>webapp-cicd-db · private")]
  USERS["Internet users"]

  DEV -->|"git push / pull request"| REPO
  REPO -->|"paths: aws/project-2-cicd-pipeline/**"| TEST
  TEST -->|"needs: test"| BUILD
  BUILD --> RENDER --> DEPLOY
  BUILD -->|"docker push<br/>tag = commit SHA"| ECR
  DEPLOY -->|"register revision<br/>update service"| ECS
  RENDER -->|"read secret ARN<br/>append secrets block"| SM
  ECR -.->|"image pull"| ECS
  SM -.->|"PG* injected<br/>at start-up"| ECS
  ECS -->|"awslogs"| CW
  ECS -->|"TCP 5432 · TLS"| RDS
  ECS -.->|"registers task IPs"| TG
  USERS -->|"HTTP :80"| ALB
  ALB -->|"forward"| TG
  TG -->|"health-checked task IPs"| ECS
```

### 2.2 Network and scaling

```mermaid
flowchart TB
  NET(("Internet"))

  subgraph AWS["AWS account · af-south-1"]
    subgraph VPC["Shared VPC projects-vpc · 10.0.0.0/24"]
      IGW["Internet Gateway<br/>igw-076f37231b0d57e6e"]
      ALB["ALB webapp-cicd-alb<br/>internet-facing · HTTP :80"]
      TG["Target group<br/>webapp-cicd-target-group · :3001<br/>health check GET /"]
      SG["Security group webapp-cicd-sg<br/>ingress 80 and 3001 from 0.0.0.0/0"]
      SVC["ECS service webapp-cicd-service<br/>Fargate · desired 1 at snapshot"]

      subgraph AZA["af-south-1a"]
        PUBA["Public subnet<br/>10.0.0.0/28"]
        PRIVA["Private subnet<br/>10.0.0.128/28"]
        TASKA["Fargate task<br/>webapp :3001"]
      end

      subgraph AZB["af-south-1b"]
        PUBB["Public subnet<br/>10.0.0.16/28"]
        PRIVB["Private subnet<br/>10.0.0.144/28"]
        TASKB["Fargate tasks<br/>webapp :3001"]
      end

      DBSG["Security group webapp-cicd-db-sg<br/>ingress 5432 from webapp-cicd-sg only"]
      RDS[("RDS PostgreSQL webapp-cicd-db<br/>db.t4g.micro · private · encrypted")]
      SM["Secrets Manager<br/>webapp-cicd/database"]
    end

    subgraph OPS["Observability and scaling"]
      CW["CloudWatch Logs<br/>/ecs/webapp-cicd-task"]
      ALARMS["CloudWatch alarms<br/>High > 30% · Low < 27%"]
      AAS["Application Auto Scaling<br/>min 1 · max 3 · target 30%"]
    end
  end

  NET --> IGW --> ALB
  ALB --> TG
  TG --> TASKA
  TG --> TASKB
  SVC --> TASKA
  SVC --> TASKB
  SM -->|"PG* at start-up"| TASKA
  SM -->|"PG* at start-up"| TASKB
  TASKA -->|"TCP 5432 TLS"| DBSG
  TASKB -->|"TCP 5432 TLS"| DBSG
  DBSG --> RDS
  RDS --- PRIVA
  RDS --- PRIVB
  TASKA --> CW
  TASKB --> CW
  TASKA --> ALARMS
  TASKB --> ALARMS
  ALARMS --> AAS
  AAS -->|"adjusts desiredCount"| SVC
```

### 2.3 ASCII fallback

```text
                         ┌──────────────────────────────────┐
                         │ GitHub repository (main branch)  │
                         └────────────────┬─────────────────┘
                                          │ push / pull request
                                          ▼
                         ┌──────────────────────────────────┐
                         │ GitHub Actions deploy-aws.yml    │
                         │  1. test + coverage gates        │
                         │  2. build Docker image           │
                         │  3. push image (commit SHA tag)  │
                         │  4. render task definition       │
                         │     (+ secret references)        │
                         │  5. update ECS service           │
                         └───────────┬──────────────┬───────┘
                                     │              │
                          push image │              │ update service
                                     ▼              ▼
                         ┌───────────────────┐  ┌─────────────────────────┐
                         │ Amazon ECR        │  │ ECS Fargate             │
                         │ my-webapp         │─▶│ webapp-cicd-service     │
                         └───────────────────┘  └───┬────────┬────────┬───┘
                                                     │        │        │
                                        PG* at start │        │ logs   │ register
                                                     ▼        ▼        ▼ task IPs
                                    ┌──────────────────┐ ┌────────┐ ┌───────────────┐
                                    │ Secrets Manager  │ │ Cloud- │ │ Target group  │
                                    │ webapp-cicd/     │ │ Watch  │ │ :3001         │
                                    │ database         │ │ Logs   │ │               │
                                    └──────────────────┘ └────────┘ └───────┬───────┘
                                                                           │
                                                        ┌──────────────────▼─────────┐
                                                        │ ALB webapp-cicd-alb :80    │
                                                        └──────────────▲─────────────┘
                                                                       │ HTTP
                                                                 ┌─────┴─────┐
                                                                 │ Internet  │
                                                                 └───────────┘

     ECS tasks ── TCP 5432 (TLS) ──▶ webapp-cicd-db-sg ──▶ RDS PostgreSQL
                                                            webapp-cicd-db
                                                            private subnets
                                                            (no public IP)
```

---

## 3. Request flow

1. A user resolves `webapp-cicd-alb-418240204.af-south-1.elb.amazonaws.com`
   and sends HTTP traffic to port `80`.
2. The internet-facing ALB listener forwards **100%** of traffic to
   `webapp-cicd-target-group`; stickiness is disabled.
3. The target group is an **IP target group** on port `3001`. ECS registers each
   task's `awsvpc` ENI address as a target.
4. The ALB sends requests only to targets that pass `GET /` with a `200`
   response (every 30s; 5 successes to become healthy, 2 failures to become
   unhealthy).
5. The container logs stdout/stderr to CloudWatch Logs through the `awslogs`
   driver.
6. At start-up the ECS agent reads `webapp-cicd/database` with the execution
   role and injects `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`,
   and `PGSSLMODE` as environment variables. It resolves `:key::` per key, so
   the password never appears in the task definition, the image, or the logs.
7. `GET /health` runs `SELECT 1` through the `pg` pool. It returns `200` with
   `database.status: "up"`, `503` with `"down"` when RDS is unreachable, and
   `"not-configured"` when the `PG*` variables are absent.
8. `GET /api/db` runs `SELECT version(), current_database(), now()` and returns
   the result. The connection uses TLS (`sslmode=require`).
9. Database traffic goes from the task's ENI to the RDS endpoint on `5432`. The
   RDS instance is in the **private** subnets and has no public IP; only
   `webapp-cicd-sg` is allowed by `webapp-cicd-db-sg`. Because both are in the
   same VPC, the traffic uses the local route — no NAT gateway or internet path.
10. Tasks run in the two public subnets and have public IPs, so port `3001` is
    also directly reachable. The ALB DNS name is the stable URL to use.

---

## 4. CI/CD pipeline

Workflow: [`.github/workflows/deploy-aws.yml`](../../../.github/workflows/deploy-aws.yml)

### Trigger

- Push to `main` that touches `aws/project-2-cicd-pipeline/**` or the workflow.
- Pull request to `main` with the same path filters (test job only).
- Manual `workflow_dispatch`.

### Test job

1. Checkout the repository.
2. Install Node.js 18 and run `npm ci`.
3. Run `npm run test:coverage` (the suite covers the database pool in its
   configured, not-configured, and failing-connection paths).
4. Enforce coverage thresholds with `npm run coverage:check`.
5. Publish and upload the coverage report.
6. Build the Docker image to validate the `Dockerfile`.

### Deploy job

Runs only on `main` and only after the test job succeeds.

1. Validate that the required repository secrets resolve, including
   `DB_SECRET_NAME` (default `webapp-cicd/database`).
2. Authenticate to AWS with `AWS_ACCESS_KEY_ID` /
   `AWS_SECRET_ACCESS_KEY` for `github-actions-user`.
3. Log in to Amazon ECR.
4. Build and push the image tagged with the **full commit SHA**.
5. Download the current task definition (`webapp-cicd-task`).
6. Resolve the secret ARN with `secretsmanager:DescribeSecret` and inject the
   six `PG*` entries into `containerDefinitions[0].secrets`.
7. Render a new revision with the new image and the secret references.
8. Deploy the revision to `webapp-cicd-service` and wait for service stability.
9. Print the task public IP and console links.

Step 6 is required because Terraform ignores `container_definitions`: every
revision is rendered from the **live** task definition, so the workflow — not
just the first setup — has to keep the `secrets` block attached.

Terraform deliberately does **not** own task-definition revisions or the
service's desired count; those are owned by CI and Application Auto Scaling
respectively.

---

## 5. Live resource inventory

### Workload

| Item | Value |
| --- | --- |
| ECS cluster | `webapp-cicd-cluster` |
| ECS service | `webapp-cicd-service` (Fargate, `ACTIVE`) |
| Desired / running at snapshot | `1` / `1` |
| Task definition family | `webapp-cicd-task` |
| Live revision | `30` (registered by CI) |
| Task size | `256` CPU units (0.25 vCPU), `512` MiB |
| Network mode | `awsvpc`, public IP enabled |
| Container | `webapp`, port `3001`, `ENVIRONMENT=production` |
| Image | `123456789012.dkr.ecr.af-south-1.amazonaws.com/my-webapp:50d5c36602142a3bdee1040991800e65b0425492` |
| Secrets injected | `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`, `PGSSLMODE` from `webapp-cicd/database` |
| Execution role | `ecsTaskExecutionRole-webapp-cicd-cluster` |
| Log group | `/ecs/webapp-cicd-task` (no retention configured) |

### Registry

| Item | Value |
| --- | --- |
| Repository | `my-webapp` |
| URI | `123456789012.dkr.ecr.af-south-1.amazonaws.com/my-webapp` |
| Scan on push | enabled |
| Tag mutability | mutable |
| Lifecycle policy | keep 1 tagged + 1 untagged image |
| Encryption | AES-256 |

### Database

| Item | Value |
| --- | --- |
| Engine | RDS for PostgreSQL `16.16` |
| Identifier | `webapp-cicd-db` |
| Class and storage | `db.t4g.micro`, 20 GiB `gp3`, autoscaling to 100 GiB |
| Encryption | storage encrypted (AWS-managed key) |
| Availability | single-AZ, no standby |
| Public access | **disabled** — no public IP, private subnets only |
| Subnet group | `webapp-cicd-db-subnet-group` (`subnet-072575ff2f1fd1fcf` 1a, `subnet-0bbffe824666f5036` 1b) |
| Security group | `webapp-cicd-db-sg` / `sg-06c638daf9edbc1a0` |
| Ingress | TCP `5432` from `webapp-cicd-sg` only |
| Endpoint | `webapp-cicd-db.c9e6mykw6n1j.af-south-1.rds.amazonaws.com:5432` |
| Database / master user | `webapp` / `webapp` |
| Backups | 7-day retention, `03:00–04:00` UTC window |
| Maintenance | `sun:04:00–sun:05:00` UTC |
| Deletion protection | disabled (lab setting) |
| Schema | none yet — `/api/db` only runs a read-only `SELECT` |

The instance lives in the **private** subnets, which have no NAT gateway and no
VPC endpoints. That is fine for serving connections, but it means a rotation
Lambda would have no egress; see
[`../secrets-manager/README.md`](../secrets-manager/README.md).

### Secrets Manager

| Item | Value |
| --- | --- |
| Secret | `webapp-cicd/database` |
| Keys | `username`, `password`, `host`, `port`, `dbname`, `engine`, `sslmode` |
| Password | 32 characters, generated; also present in Terraform state |
| Consumer | ECS agent, using the execution role (`GetSecretValue`) |
| CI access | `github-actions-user` has `DescribeSecret` only |
| Rotation | manual (`update-secret` + `modify-db-instance`); automatic rotation is not configured |

### Load balancing and networking

| Item | Value |
| --- | --- |
| ALB | `webapp-cicd-alb` (internet-facing, active) |
| ALB DNS | `webapp-cicd-alb-418240204.af-south-1.elb.amazonaws.com` |
| Listener | HTTP `:80` → forward to target group |
| Target group | `webapp-cicd-target-group`, HTTP `:3001`, type `ip` |
| Health check | `GET /`, matcher `200`, interval `30s`, timeout `5s` |
| Deregistration delay | `300s` |
| VPC | `projects-vpc` / `vpc-0c37e8d80dfbf822e` / `10.0.0.0/24` |
| Public subnets | `subnet-0461689d64a48fc1d` (`af-south-1a`, `10.0.0.0/28`), `subnet-032c6773d95d84e93` (`af-south-1b`, `10.0.0.16/28`) |
| Internet gateway | `igw-076f37231b0d57e6e` |
| Public route table | `rtb-097b37cae20926c47`, `0.0.0.0/0` → internet gateway |
| Security group | `webapp-cicd-sg` / `sg-0fceddfefa122f5a2` |
| Ingress | TCP `80` and `3001` from `0.0.0.0/0` |
| Egress | all traffic to `0.0.0.0/0` |

The VPC also contains two private subnets
(`projects-vpc-subnet-private1-af-south-1a`, `10.0.0.128/28`, and
`projects-vpc-subnet-private2-af-south-1b`, `10.0.0.144/28`). The RDS instance
lives there via `webapp-cicd-db-subnet-group`. There is **no NAT gateway and no
VPC endpoint**, so the private subnets can receive traffic from the VPC but
cannot reach the internet.

Security-group chaining is what connects the two tiers:
`webapp-cicd-db-sg` allows `5432` only from `webapp-cicd-sg`, so the tasks are
the only clients and the database has no route from the internet.

### Scaling and observability

| Item | Value |
| --- | --- |
| Scalable target | `service/webapp-cicd-cluster/webapp-cicd-service` |
| Capacity | min `1`, max `3` |
| Policy | `Target-tracking-auto scaling-policy` |
| Metric | `ECSServiceAverageCPUUtilization` |
| Target value | `30%` |
| Scale-out cooldown | `60s` |
| Scale-in cooldown | `60s` |
| Scale-out alarm | `CPUUtilization > 30%` for `3 × 60s` |
| Scale-in alarm | `CPUUtilization < 27%` for `15 × 60s` |
| Logs | `/ecs/webapp-cicd-task`, stream prefix `ecs` |

The **15-period scale-in alarm** is why the service stays scaled out for roughly
15 minutes after CPU drops. The 60-second cooldown is only the minimum spacing
between scaling activities, not the full scale-in delay.

### Identity and access

| Principal | Purpose | Permissions |
| --- | --- | --- |
| `github-actions-user` | GitHub Actions deploy job | `AmazonECS_FullAccess`, `AmazonEC2ContainerRegistryFullAccess`, plus inline `github-actions-secrets` (`secretsmanager:DescribeSecret` on `webapp-cicd/database` only) |
| `ecsTaskExecutionRole-webapp-cicd-cluster` | ECS agent pulls images, writes logs, injects secrets | `AmazonECSTaskExecutionRolePolicy`, plus inline `ecsTaskExecutionRole-webapp-cicd-cluster-secrets` (`secretsmanager:GetSecretValue` on the secret; `kms:Decrypt` with `kms:ViaService = secretsmanager.af-south-1.amazonaws.com`) |
| `ec2-ssm-role` (host instance) | Read-only operations from the projects server | EC2/VPC read access; no ECS/ELB/autoscaling access |

The GitHub Actions user's access key is stored only in the repository's
encrypted Actions secrets. It is not managed by Terraform.

---

## 6. Autoscaling behaviour

```mermaid
sequenceDiagram
  autonumber
  participant U as Users / load test
  participant A as ALB
  participant E as ECS service
  participant C as CloudWatch
  participant S as Application Auto Scaling

  U->>A: HTTP requests
  A->>E: forward to healthy tasks
  E->>C: ECSServiceAverageCPUUtilization
  C->>S: AlarmHigh: CPU > 30% for 3 × 60s
  S->>E: increase desiredCount (up to 3)
  Note over C,S: Scale-in: CPU < 27% for 15 × 60s
  C->>S: AlarmLow
  S->>E: decrease desiredCount (down to 1)
```

Expected behaviour under sustained load:

- CPU rises above `30%`.
- The high alarm needs **3 consecutive 1-minute periods**, so the first
  scale-out starts roughly **3 minutes** after load begins.
- ECS starts a new task and waits for ALB health checks (about 60–90 seconds).
- Because service CPU is an **average across tasks**, adding tasks can push the
  average back below `30%`, which can trigger scale-in again. This is normal
  target-tracking behaviour.
- Scale-in takes about **15 minutes** of low CPU because of the 15-period low
  alarm.

The load generator in [`../autoscaling/load_test.py`](../autoscaling/load_test.py)
is designed around this timing.

---

## 7. Accessing the AWS account

The projects server has an instance role (`ec2-ssm-role`) that is read-only and
does **not** include ECS, ELB, or Application Auto Scaling permissions. Use the
existing SSO administrator profile for those services:

```bash
aws sso login --profile assetsync-sso
export AWS_PROFILE=assetsync-sso
export AWS_DEFAULT_REGION=af-south-1

aws sts get-caller-identity
```

Expected identity:

```text
Account: 123456789012
Role:    AWSReservedSSO_AdministratorAccess_...
```

Useful verification commands:

```bash
# Service state
aws ecs describe-services \
  --cluster webapp-cicd-cluster \
  --services webapp-cicd-service \
  --query 'services[0].{desired:desiredCount,running:runningCount,taskDefinition:taskDefinition}'

# Target health
aws elbv2 describe-target-health \
  --target-group-arn arn:aws:elasticloadbalancing:af-south-1:123456789012:targetgroup/webapp-cicd-target-group/3fd3bda7e4836cca \
  --query 'TargetHealthDescriptions[].{target:Target.Id,state:TargetHealth.State}'

# Scaling policy
aws application-autoscaling describe-scaling-policies \
  --service-namespace ecs \
  --query 'ScalingPolicies[].{name:PolicyName,target:TargetTrackingScalingPolicyConfiguration.TargetValue}'

# Live app
curl -i http://webapp-cicd-alb-418240204.af-south-1.elb.amazonaws.com/health
```

SSO credentials are temporary and cached under `~/.aws/sso/cache`. Never commit
access keys, SSO tokens, or `terraform.tfstate` to the repository.

---

## 8. State drift

The live account has drifted from the Terraform configuration. Read this before
running `terraform apply`.

1. **ALB name mismatch.** Terraform's default is
   `webapp-cicd-loadbalancer`, but the live ALB is `webapp-cicd-alb`. The state
   also references an ALB ARN that no longer exists. A plan may propose creating
   a **second** ALB rather than adopting the live one.
2. **Stale Terraform outputs.** `terraform output` still prints the old
   `webapp-cicd-loadbalancer-1685772696...` DNS name. The working URL is
   `webapp-cicd-alb-418240204...`.
3. **Task definition revision.** State tracks revision `25`; the live service
   uses revision `30`, registered by CI. This is expected because CI owns task
   definition revisions.
4. **Stale autoscaling comment.** `terraform/autoscaling.tf` mentions alarms at
   `> 70%` and `< 63%`. The live target-tracking alarms are `> 30%` and `< 27%`,
   derived from the `30%` target.
5. **Desired count.** The live service is at `1` task. Terraform ignores
   `desired_count` because Application Auto Scaling owns it.
6. **Terraform state is local.** `terraform.tfstate` contains resource IDs and
   the generated database password, so treat it as a credential and back it up
   privately. For shared use, move it to an S3 backend with locking.
7. **Database and secret were imported.** The RDS instance, subnet group, DB
   security group and rule, secret, secret version, and both IAM policies were
   created by hand first and then adopted with `terraform import`. Because
   `random_password.db` has no remote identity, the next plan proposes creating
   it and **rotating the password** (instance password + new secret version).
   Applying also creates the Terraform-managed ALB from item 1.

Until the ALB naming drift is resolved, prefer `terraform plan` over
`terraform apply`, and treat the live account as the source of truth for the
load balancer.

---

## 9. Security and cost notes

- **HTTP only.** There is no HTTPS listener, ACM certificate, custom domain, or
  WAF. Do not send sensitive data to this endpoint.
- **Shared security group.** The ALB and tasks share `webapp-cicd-sg`, and both
  ports `80` and `3001` are open to `0.0.0.0/0`. In production, give the ALB its
  own group and allow only the ALB to reach `3001`.
- **Public tasks.** Fargate tasks receive public IPs for image pulls and direct
  access. A private-subnet + NAT design would reduce exposure.
- **Broad CI permissions.** `github-actions-user` has full ECS and ECR managed
  policies and a long-lived access key. Scope these down and rotate keys.
- **No log retention.** `/ecs/webapp-cicd-task` has no retention period, so logs
  are kept indefinitely unless you set one.
- **`/api/db` is public.** It returns the PostgreSQL version, database name, and
  server time to anyone who reaches the ALB. That is useful for a demo and is
  an information leak in production — gate it or return a bare status.
- **Database exposure is tight, durability is not.** The instance has no public
  IP and accepts `5432` only from the task security group, and storage is
  encrypted. But it is single-AZ, deletion protection is off, and automatic
  secret rotation is not configured (the private subnets have no egress).
- **Database credentials live in two places.** Secrets Manager is the runtime
  source; `terraform.tfstate` also holds the generated password. Protect the
  state file accordingly.
- **Cost.** Fargate tasks, the ALB, ECR storage, CloudWatch Logs, and the RDS
  instance incur charges while the stack runs. One task was running at snapshot
  time. The database bills continuously even when the service is scaled to
  zero, and gp3 storage autoscaling can grow it to 100 GiB.

Cleanup commands are in the
[project README](../README.md#-clean-up-resources).

---

## 10. Related documentation

| Document | Contents |
| --- | --- |
| [Project README](../README.md) | Full setup, deployment, troubleshooting, and cleanup |
| [Terraform README](../terraform/README.md) | Import/adoption model, Terraform ownership, and the by-hand import procedure |
| [Database README](../database/README.md) | RDS walkthrough: subnet group, security group, instance, verification, cleanup |
| [Secrets Manager README](../secrets-manager/README.md) | Secret shape, IAM, task wiring, rotation, troubleshooting |
| [AWS setup script README](../aws-script/README.md) | What `aws_setup.sh` creates and how to re-run it |
| [Autoscaling README](../autoscaling/README.md) | Load-test design and expected scaling timeline |
| [Blue/green README](../blue-green/README.md) | Blue/green deployment notes |
| [`deploy-aws.yml`](../../../.github/workflows/deploy-aws.yml) | CI/CD workflow definition |
