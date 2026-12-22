# Djangoapp: Django on AWS ECS Fargate with Terraform
 
 
A Django sign-up / login app with profile pictures, containerized with Docker and deployed to AWS. The infrastructure is defined in Terraform: a custom VPC, an Application Load Balancer, ECS Fargate, a private PostgreSQL database on RDS, ECR and Secrets Manager. A GitHub Actions pipeline tests and scans every change, and once CI passes on `main`, a separate CD workflow deploys the new version to ECS. It logs in to AWS with **GitHub OIDC**, so no AWS keys are stored in GitHub.
 
This is my second DevOps portfolio project. The first one deployed a Node.js app to a single EC2 instance, set up with Terraform, Ansible and Nginx. This one moves to containers and managed services: no servers to patch, no SSH, and no long-lived secrets in code.
 
> **Status:** deployed to AWS and verified end to end, including a live CD run: a merged pull request was built, pushed to ECR and rolled out to ECS automatically, with GitHub logging in to AWS through OIDC. The stack is torn down between sessions to keep costs at zero, and CD is switched off with a repository variable while it's down. Rebuild it any time with the [deployment runbook](#deployment-runbook).
 
---
 
## Table of contents
 
- [Architecture](#architecture)
- [Tech stack](#tech-stack)
- [Features](#features)
- [Repository layout](#repository-layout)
- [Run it locally](#run-it-locally)
- [CI pipeline](#ci-pipeline)
- [CD pipeline (GitHub OIDC)](#cd-pipeline-github-oidc)
- [Infrastructure (Terraform)](#infrastructure-terraform)
- [Security design](#security-design)
- [Deployment runbook](#deployment-runbook)
- [Accessing the database](#accessing-the-database)
- [Verification and experiments](#verification-and-experiments)
- [Tear down](#tear-down)
- [Cost](#cost)
- [Design decisions and trade-offs](#design-decisions-and-trade-offs)
- [Known limitations](#known-limitations)
- [Roadmap](#roadmap)
- [What I learned](#what-i-learned)
 
---
 
## Architecture
 
```mermaid
flowchart LR
    visitor([Visitor]) -->|HTTP :80| alb
 
    subgraph vpc[VPC 10.0.0.0/16, us-east-1]
        subgraph pub[Public subnets, 1a and 1b]
            alb[Application Load Balancer]
            task[ECS Fargate task<br/>Django + gunicorn :8000]
        end
        subgraph priv[Private subnets, 1a and 1b]
            rds[(RDS PostgreSQL 16)]
        end
        alb -->|:8000, alb-sg to app-sg| task
        task -->|:5432 TLS verify-full, app-sg to db-sg| rds
    end
 
    task -->|pull image| ecr[(ECR)]
    task -->|secrets at startup| sm[Secrets Manager]
    task -->|logs| cw[CloudWatch Logs]
    admin([Admin]) -->|ECS Exec over SSM, no open ports| task
    dev([Developer]) -->|PR, merge to main| ci[GitHub Actions CI]
    ci -->|passed on main: workflow_run| cd[GitHub Actions CD]
    cd -->|OIDC token, AssumeRoleWithWebIdentity| sts[AWS STS<br/>1-hour credentials]
    cd -->|push image :commit-SHA| ecr
    cd -->|new task definition revision,<br/>rolling deploy| task
```
 
### How a request flows
 
1. The visitor's browser sends a request to the **ALB** on port 80.
2. The ALB listener forwards it to the **target group**, a list of running tasks' addresses (`IP:8000`).
   - The **ECS service** keeps `desired_count` tasks running (currently 1). Each task runs on its own Fargate machine, in either public subnet (AZ 1a or 1b).
   - When a task starts, ECS **registers its IP** in the target group automatically. When it stops, ECS **removes** it.
   - Each address has a health status (`initial`, `healthy`, `unhealthy`, `draining`), and the ALB **only sends traffic to `healthy` ones**.
   - If a task or a whole AZ fails, ECS starts a **new task (new IP) in a healthy subnet** and updates the list, so visitors keep using the same ALB address. With one task there's a brief outage; with `desired_count = 2` (one per AZ), the surviving task keeps serving.
3. The **Fargate task** receives the request on port 8000. Gunicorn hands it to Django: middleware, then URLs, then the view.
4. If the view needs data, Django connects to **RDS**. It finds RDS by its DNS name, which resolves to a private IP. The connection uses **TLS with certificate verification** and the database password that ECS injected at startup.
5. The response goes back through the ALB to the browser.
 
### Health checks
 
Every 15 seconds the ALB calls `GET /health/`. A small middleware at the very top of the Django middleware stack answers `200 ok`. It runs *before* Django's host check, because the ALB sends the task's private IP as the `Host` header and the host check would otherwise reject it with 400. Three failures in a row mark the task unhealthy, and ECS replaces it.
 
### Public vs private addresses
 
Every resource inside the VPC has a **private IP** from its subnet's range. A "public subnet" only means the subnet has a **route to the internet gateway**; resources there *can* also get a public IP.
 
| Resource | DNS name | Private IP | Public IP | Reachable from the internet? |
|---|---|---|---|---|
| **ALB** | `djangoapp-alb-…elb.amazonaws.com` | ✅ (one per AZ) | ✅ | ✅ yes, on port 80 (that's its job) |
| **ECS task** (the app) | none | ✅ `10.0.1.x` / `10.0.2.x` | ✅ (`assign_public_ip = true`) | ❌ no: `app-sg` only allows `alb-sg` |
| **RDS** | `djangoapp-db.…rds.amazonaws.com` | ✅ `10.0.11.x` / `10.0.12.x` | ❌ | ❌ no (private subnet, no public IP) |
 
- **Every task has both a private and a public IP.**
  - The **private IP** (`10.0.1.x` / `10.0.2.x`) is its address inside the VPC. The ALB uses it to send visitors to the task.
  - The **public IP** (`assign_public_ip = true`) is **only for outbound traffic**: pulling the image from ECR, and reaching Secrets Manager, CloudWatch Logs and SSM. These AWS services sit outside the VPC, and the internet gateway can only carry traffic for resources that have a public IP. (It maps each private IP to its public IP one-to-one.)
  - **Inbound traffic to the public IP is blocked by `app-sg`**, which only allows TCP 8000 from `alb-sg`. The task can go *out*, but nobody on the internet can come *in*. To check: `curl -m 10 http://<task-public-ip>:8000/health/` times out.
 
  ```
  in:   internet → internet gateway → ALB → task's PRIVATE IP :8000   (allowed: comes from alb-sg)
  out:  task → its PUBLIC IP → internet gateway → ECR / Secrets Manager / CloudWatch / SSM
  ```
 
- **To keep tasks in private subnets only (no public IP), you need another way out.** A task with only a private IP can't use the internet gateway, so it couldn't pull its image (`CannotPullContainerError`). The options:
 
  | Option | How it works | Approximate cost |
  |---|---|---|
  | **Public IP + internet gateway** (this project) | each task gets its own public IP for outbound traffic | ~$3.60/month per task (the public IPv4 charge) |
  | **NAT gateway** | tasks live in **private** subnets; outbound traffic goes through the NAT, which shares one public IP | ~$32/month per NAT, plus data charges (one per AZ for high availability) |
  | **VPC endpoints** | private paths straight to ECR, Secrets Manager, CloudWatch Logs, SSM and S3, without the internet | ~$7/month per interface endpoint per AZ; the S3 gateway endpoint is free |
 
  This project uses public IPs to stay low-cost, and relies on `app-sg` to keep inbound traffic closed. A production setup would usually put tasks in **private subnets behind a NAT gateway or VPC endpoints**, so the tasks have no public address at all.
- **The ALB sends traffic to tasks by their private IP only** (`target_type = "ip"`). The ALB and the tasks sit in the same VPC, so this traffic never leaves AWS's private network, and `app-sg` sees it coming from `alb-sg`.
- **Visitors use the ALB's DNS name**, never an IP. The ALB's own public IPs can change; the name doesn't. The RDS name can be looked up publicly, but it resolves to a **private** IP, so being able to look up the name doesn't mean you can connect.
 
### Why an ALB, instead of pointing DNS straight at a task?
 
Tasks are in public subnets with public IPs, so technically you *could* skip the ALB: open `app-sg` to the internet and point a DNS record at a task's public IP. It would break in practice:
 
| Without an ALB | With an ALB |
|---|---|
| a task's IP **changes on every restart, deploy or self-heal**, so the DNS record goes stale | a **stable DNS name**; ECS keeps the target group's IPs up to date automatically |
| no health checks: users keep hitting a frozen or dead task | unhealthy tasks are taken out of rotation, and ECS replaces them |
| every deploy is an outage | rolling deploys: traffic shifts to the new task once it's healthy |
| can't spread traffic over several tasks or AZs | load balancing across tasks in both AZs |
| gunicorn exposed directly on port 8000 | only the ALB faces the internet; the app stays hidden |
| HTTPS has to be handled inside the app | a free, auto-renewing ACM certificate on the ALB (planned) |
 
That's worth the ALB's ~$16–20 per month. For a single long-lived server, a fixed IP plus Nginx is fine; that's what my first, EC2-based project did. ECS tasks are disposable by design, so they need a stable front door.
 
---
 
## Tech stack
 
| Layer | Technology |
|---|---|
| Application | Python 3.12, Django 5.2, gunicorn, WhiteNoise, psycopg 3, Pillow |
| Containers | Docker (non-root user), Docker Compose for local development |
| Database | PostgreSQL 16 (a container locally, Amazon RDS in AWS) |
| Infrastructure as code | Terraform ≥ 1.10, AWS provider 6.x, S3 remote state with native locking |
| AWS | VPC, ALB, ECS Fargate, ECR, RDS, Secrets Manager, IAM (incl. an OIDC identity provider), STS, CloudWatch Logs, SSM (ECS Exec) |
| CI | GitHub Actions: Ruff, pytest, gitleaks, bandit, pip-audit, Trivy |
| CD | GitHub Actions (`workflow_run`), GitHub OIDC + STS, `amazon-ecr-login`, `amazon-ecs-render-task-definition`, `amazon-ecs-deploy-task-definition` |
| Supply chain | Dependabot (pip, Docker, GitHub Actions) |
 
---
 
## Features
 
- Sign up, log in and log out, using a custom `User` model with an optional phone number
- Upload, change and remove a profile picture (2 MB limit; a default avatar is shown otherwise)
- Django admin for managing users
- A `/health/` endpoint for the load balancer
- The same Docker image runs on a laptop, in CI and in AWS. Only the environment variables change.
 
---
 
## Repository layout
 
```
.
├── app/                         # Django project
│   ├── accounts/                # custom User model, forms, views, tests
│   ├── config/                  # settings, urls, health-check middleware
│   ├── templates/  static/      # HTML, CSS, default avatar
│   └── certs/global-bundle.pem  # AWS RDS CA bundle (public), used for TLS verify-full
├── Dockerfile                   # python:3.12-slim, non-root "app" user, gunicorn :8000
├── docker-compose.yml           # local web + postgres
├── requirements.txt             # runtime dependencies
├── requirements-dev.txt         # + pytest, ruff, bandit, pip-audit
├── pyproject.toml               # pytest + ruff configuration
├── .github/
│   ├── workflows/ci.yml         # lint, test, security, docker jobs
│   ├── workflows/cd.yml         # deploy to ECS after CI passes on main
│   └── dependabot.yml
└── infra/
    ├── bootstrap/               # one-time setup: the S3 bucket for Terraform state (local state)
    └── main/                    # everything else (remote state in S3)
        ├── versions.tf  variables.tf  outputs.tf
        ├── network.tf           # VPC, subnets, internet gateway, route tables
        ├── security.tf          # ALB and app security groups
        ├── alb.tf               # load balancer, listener, target group + health check
        ├── ecr.tf               # image repository (immutable tags, scan on push)
        ├── rds.tf               # DB security group, subnet group, PostgreSQL instance
        ├── iam.tf               # ECS execution role + task role
        ├── github-oidc.tf       # GitHub OIDC provider + deploy role for CD
        ├── secrets.tf           # Secrets Manager box for the Django secret key
        └── ecs.tf               # cluster, log group, task definition, service
```
 
---
 
## Run it locally
 
**Requirements:** Docker, Python 3.12 (for running tests outside Docker), and WSL or Linux/macOS.
 
```bash
git clone https://github.com/myuphan/Djangoapp.git
cd Djangoapp
```
 
Create a `.env` file in the project root. It's gitignored, so it never gets committed.
 
```dotenv
DJANGO_SECRET_KEY=change-me-local-only
DJANGO_DEBUG=true
DJANGO_ALLOWED_HOSTS=localhost,127.0.0.1
POSTGRES_HOST=db
POSTGRES_PORT=5432
POSTGRES_DB=app
POSTGRES_USER=app
POSTGRES_PASSWORD=please-change-this-locally
```
 
Start the app, create the tables and an admin account:
 
```bash
docker compose up --build
docker compose exec web python manage.py migrate
docker compose exec web python manage.py createsuperuser
```
 
Then open http://localhost:8000. To run the tests:
 
```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
python -m pytest -v
```
 
---
 
## CI pipeline
 
`.github/workflows/ci.yml` runs on every pull request into `main` and every push to `main`, with read-only permissions (`contents: read`). On a pull request it tests the result of merging the branch into `main`.
 
| Job | What it checks |
|---|---|
| **lint** | `ruff check` and `ruff format --check` |
| **test** | `pytest` against a real PostgreSQL 16 service container |
| **security** | **gitleaks** (secrets in Git history), **bandit** (insecure Python patterns), **pip-audit** (known-vulnerable dependencies) |
| **docker** | builds the image, then runs **Trivy**: once as a full report, once as a gate that fails on fixable HIGH/CRITICAL vulnerabilities. Runs only after lint and test pass. |
 
Dependabot opens weekly pull requests for pip packages, the Docker base image and GitHub Actions versions.
 
---
 
## CD pipeline (GitHub OIDC)
 
`.github/workflows/cd.yml` deploys every change that passes CI on `main`. Terraform builds the infrastructure; CD only ships new **versions of the app** into it.
 
### When it runs
 
```
PR opened/updated ──► CI runs (tests the merge preview)     CD does NOT run
merge into main ────► CI runs on main ──passes──► CD runs ──► new version live
                                      ──fails───► CD skipped, nothing deployed
```
 
CD is a **separate workflow**, triggered by `workflow_run` when the `CI` workflow completes on `main`. The job only runs when all three are true:
 
| Condition | Why |
|---|---|
| `github.event.workflow_run.conclusion == 'success'` | a failed CI never deploys |
| `github.event.workflow_run.event == 'push'` | only a real push/merge to `main` deploys, never a pull request |
| `vars.DEPLOY_ENABLED == 'true'` | an on/off switch (a repository **variable**, not a secret). It's `false` whenever the AWS stack is destroyed, so CD shows as *skipped* instead of failing. |
 
`concurrency: production` makes deploys run one at a time; if several merges land close together, the newest waiting run wins.
 
### How GitHub logs in to AWS without keys
 
```
GitHub Actions job ──(1) asks GitHub's OIDC issuer for a signed token──► token: repo, branch, audience
                   ──(2) AssumeRoleWithWebIdentity(token, deploy role)──► AWS STS
STS checks: signed by token.actions.githubusercontent.com? aud = sts.amazonaws.com?
            sub = repo:myuphan@208054461/Djangoapp@1453182016:ref:refs/heads/main?  ──► 1-hour credentials
                   ──(3) ecr:GetAuthorizationToken──► ECR ──► 12-hour docker login
```
 
- `permissions: id-token: write` lets the job request the token. `aws-actions/configure-aws-credentials` does steps 1 and 2.
- **Nothing is stored in GitHub**: no access keys, no secrets. The role ARN and the switch are plain repository variables / workflow env.
- The trust policy pins the token's `sub` to **this repository's `main` branch**, so pull requests, other branches, tags and forks can't assume the role.
- GitHub's `sub` for this repo includes the **numeric owner and repository IDs** (`myuphan@208054461/Djangoapp@1453182016`), not just the names. IDs never change, so if the repo were deleted and someone recreated one with the same name, its tokens wouldn't match. The IDs aren't secret. (The first live run failed until the trust policy used this exact format; see [problems I hit](#problems-i-hit-and-how-i-fixed-them).)
 
`infra/main/github-oidc.tf` creates three resources:
 
| Resource | What it is |
|---|---|
| `aws_iam_openid_connect_provider.github` | tells IAM to trust tokens signed by `https://token.actions.githubusercontent.com` with audience `sts.amazonaws.com` (one per AWS account, shared by every repo that deploys there) |
| `aws_iam_role.github_deploy` | `djangoapp-github-deploy`: the role CD wears. Its trust policy checks `aud` and `sub`. |
| `aws_iam_role_policy.github_deploy` | what the role may do, and nothing else (below) |
 
### What the deploy role can do (least privilege)
 
| Statement | Actions | Resource | Used by |
|---|---|---|---|
| `EcrLogin` | `ecr:GetAuthorizationToken` | `*` (AWS doesn't support narrowing this one) | `docker login` |
| `EcrPush` | layer upload actions, `PutImage`, `BatchGetImage` | **only** the `djangoapp` repository | `docker push` |
| `TaskDefinition` | `ecs:DescribeTaskDefinition`, `RegisterTaskDefinition`, `DescribeTasks` | `*` (no resource-level support) | read the current recipe, register the new one |
| `DeployService` | `ecs:UpdateService`, `DescribeServices` | **only** the `djangoapp` service | switch the service to the new revision |
| `RunMigrations` | `ecs:RunTask` | **only** `task-definition/djangoapp:*` | reserved for the planned migrate step (not used by `cd.yml` yet) |
| `PassTaskRoles` | `iam:PassRole` | **only** the execution and task roles, with `iam:PassedToService = ecs-tasks.amazonaws.com` | lets ECS use those two roles for the new revision, without letting CD hand them to anything else |
 
The deploy role can't read Secrets Manager, touch RDS or the network, or change IAM.
 
### The steps
 
| # | Step | What happens |
|---|---|---|
| 1 | Checkout | the exact commit CI tested (`workflow_run.head_sha`) |
| 2 | Configure AWS credentials | OIDC → STS → temporary credentials for `djangoapp-github-deploy` |
| 3 | Log in to ECR | `aws-actions/amazon-ecr-login` |
| 4 | Build and push | `docker build` + `docker push` as `…/djangoapp:<commit-SHA>`, so every running version maps to one commit |
| 5 | Download the current task definition | `aws ecs describe-task-definition --task-definition djangoapp` (the latest revision) |
| 6 | Render | `amazon-ecs-render-task-definition` swaps only the `web` container's image for the new SHA. CPU, memory, env vars, secrets and roles stay as Terraform set them. |
| 7 | Deploy | `amazon-ecs-deploy-task-definition` registers the new revision (`djangoapp:N+1`), calls `UpdateService`, and waits for the service to be stable: the new task passes health checks, then the old one drains |
 
**Not yet automated: migrations.** Today `migrate` runs by hand through ECS Exec (see the [runbook](#5-create-the-database-tables-and-an-admin)). The deploy role already allows it, and the planned step 8 is a one-off `aws ecs run-task` from the new revision, in the service's subnets and security group, with the command overridden to `python manage.py migrate --noinput`, failing the job if the exit code isn't `0`.
 
### Terraform vs CD: who owns what
 
| Owner | Owns | How often |
|---|---|---|
| **Terraform** | VPC, ALB, RDS, IAM, ECR, the ECS cluster and the service's settings (desired count, network, load balancer), and the task definition's CPU / memory / env vars / secrets | rarely, on purpose |
| **CD** | which **image** runs, by registering new task definition revisions | on every merge |
 
The service has `lifecycle { ignore_changes = [task_definition] }`. Without it, the next `terraform apply` would see that the service runs CD's revision instead of the one in `ecs.tf` and roll the app back. A Terraform change to the task definition (say, more CPU) registers a new revision that the service doesn't use yet; the **next CD deploy** picks it up, because step 5 always starts from the latest revision and step 6 swaps in the new image.
 
### Testing CD
 
1. Rebuild the stack with the [deployment runbook](#deployment-runbook) (steps 1–5).
2. `gh variable set DEPLOY_ENABLED --body "true"`
3. Change some visible text on a branch, open a pull request, and wait for CI: only CI runs.
4. Merge. CI runs on `main`, then CD starts. `gh run watch` follows it live.
5. Check: ECR has an image tagged with the merge commit's SHA, ECS has a new task definition revision, the service's deployment completes, and the ALB URL shows the new text.
 
```bash
TD=$(aws ecs describe-services --cluster djangoapp --services djangoapp \
  --query 'services[0].taskDefinition' --output text)
aws ecs describe-task-definition --task-definition $TD \
  --query 'taskDefinition.containerDefinitions[0].image' --output text   # ends in the commit SHA
git log --oneline -1
```
 
### Rollback
 
Every revision is kept, and images are tagged by commit. To roll back, point the service at an earlier revision (`aws ecs update-service --cluster djangoapp --service djangoapp --task-definition djangoapp:<N>`), or revert the commit on `main` and let CD deploy it.
 
### CD troubleshooting
 
| Symptom | Usual cause |
|---|---|
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | the token's `sub` doesn't match the trust policy exactly, a wrong role ARN in `cd.yml`, or missing `id-token: write`. Find the `sub` GitHub really sent in **CloudTrail** (`AssumeRoleWithWebIdentity` events, field `userName`). |
| The workflow shows up under its file path and fails in 0s | the workflow file is invalid YAML (e.g. `id:render` without a space). Run `actionlint` locally, or open the run in the browser to see the line. |
| `AccessDenied … iam:PassRole` | the `PassTaskRoles` statement doesn't list the execution and task roles |
| Deploy step never finishes | the new task fails its health check. See CloudWatch Logs `/ecs/djangoapp` and the stopped task's reason. |
| CD shows *skipped* | `DEPLOY_ENABLED` isn't `true`, CI failed, or the CI run came from a pull request |
| `ImageTagAlreadyExistsException` on re-run | ECR tags are immutable, and a re-run rebuilds the same SHA tag. Re-running is fine if the run failed *before* the push step; otherwise push a new commit. |
 
---
 
## Infrastructure (Terraform)
 
The infrastructure is split into two Terraform root modules, each with its own state:
 
| Folder | Manages | State stored in |
|---|---|---|
| `infra/bootstrap` | the versioned S3 bucket that holds Terraform state | a local file (it can't store its state in a bucket that doesn't exist yet) |
| `infra/main` | everything else | `s3://djangoapp-tfstate-<account-id>/main/terraform.tfstate`, with `use_lockfile = true` |
 
### Network
 
| Subnet | AZ | CIDR | Route to the internet | Holds |
|---|---|---|---|---|
| `public_a` | us-east-1a | 10.0.1.0/24 | via the internet gateway | ALB, Fargate tasks |
| `public_b` | us-east-1b | 10.0.2.0/24 | via the internet gateway | ALB, Fargate tasks |
| `private_a` | us-east-1a | 10.0.11.0/24 | none | RDS |
| `private_b` | us-east-1b | 10.0.12.0/24 | none | RDS (standby spot) |
 
### Security groups (chained by group reference, not by IP)
 
| Group | Inbound | Outbound |
|---|---|---|
| `alb-sg` | TCP 80 from `0.0.0.0/0` | TCP 8000 to `app-sg` |
| `app-sg` | TCP 8000 **from `alb-sg` only** | all (needed for ECR, Secrets Manager, CloudWatch, SSM and RDS) |
| `db-sg` | TCP 5432 **from `app-sg` only** | none (security groups are stateful, so replies still flow) |
 
Rules reference *security groups*, not IP addresses. Fargate tasks get a new IP every time they start, so any task wearing `app-sg` is allowed in, whatever its IP.
 
### Compute (ECS Fargate)
 
- **Task definition:** 0.25 vCPU, 512 MB, `awsvpc` networking, container `web` on port 8000. Logs go to CloudWatch (`/ecs/djangoapp`, kept 7 days).
- **Service:** `desired_count = 1`, spread across both public subnets. It's registered with the ALB target group, and ECS Exec is enabled.
- **Image:** `<account>.dkr.ecr.us-east-1.amazonaws.com/djangoapp:<tag>`. ECR tags are **immutable** and images are scanned on push. A lifecycle policy keeps the 10 newest images.
 
### Database (RDS)
 
PostgreSQL 16 on `db.t4g.micro` with 20 GB of encrypted gp3 storage, in the private subnets, with `publicly_accessible = false`. The master password is **generated and stored by RDS** in Secrets Manager (`manage_master_user_password = true`), so it never appears in code, in the console or in Terraform state.
 
---
 
## Security design
 
| Concern | How it's handled |
|---|---|
| **Secrets in code** | None. Secrets live in Secrets Manager. The task definition only holds their **ARNs**, and ECS injects the values when the task starts. The Django key is generated with `secrets.token_urlsafe` and written straight to Secrets Manager with the CLI, so it never appears on screen, in Git or in Terraform state. |
| **Least-privilege IAM** | **Execution role** (used by ECS at startup): AWS's ECR-pull and logs policy, plus `secretsmanager:GetSecretValue` on *exactly two* secret ARNs. **Task role** (used by the running app): only the four `ssmmessages` actions needed for ECS Exec. The app itself can't read other secrets. |
| **Database exposure** | Three layers: a private subnet with no internet route, no public IP, and `db-sg` that only admits `app-sg`. |
| **Database traffic** | TLS with `sslmode=verify-full` against the AWS RDS CA bundle, so traffic is encrypted *and* the server's identity is verified. Verified in production with `pg_stat_ssl`: `(True, 'TLSv1.3', 'TLS_AES_256_GCM_SHA384')`. |
| **Admin access** | ECS Exec through SSM Session Manager. No SSH, no bastion host, no open inbound ports, and every session is logged in CloudTrail. |
| **Containers** | The app runs as a non-root `app` user. `.dockerignore` keeps `.env`, the venv and local media out of the image. OS packages are upgraded at build time to pick up security fixes. |
| **Fail fast** | Django refuses to start when DEBUG is off and `DJANGO_SECRET_KEY` is missing, so a misconfigured deployment fails loudly instead of running with a fallback key. |
| **CI** | Secret scanning, static analysis, dependency audit and an image vulnerability gate run on every push. |
| **CI/CD access to AWS** | GitHub OIDC instead of access keys: no long-lived credentials in GitHub. STS issues 1-hour credentials only to this repo's `main` branch, and the deploy role can only push to one ECR repo, deploy one service, run migrations, and pass the two ECS roles. |
 
---
 
## Deployment runbook
 
All commands run in **WSL / bash**, from the project root unless noted. The AWS CLI must be using **us-east-1**.
 
### 0. One-time setup
 
```bash
aws configure set region us-east-1
aws sts get-caller-identity          # confirm you're the expected IAM user, not root
 
# Session Manager plugin, needed for ECS Exec
curl "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o smp.deb
sudo dpkg -i smp.deb && rm smp.deb
 
# State bucket (only once, ever)
cd infra/bootstrap && terraform init && terraform apply && cd ../..
```
 
Also set up an AWS **Budget** with email alerts before deploying.
 
### 1. Create the image repository and the empty secret
 
Creating these two first means the ECS service starts cleanly on its first try.
 
```bash
cd infra/main
terraform init
terraform apply -target=aws_ecr_repository.app -target=aws_secretsmanager_secret.django_key
```
 
### 2. Generate the Django secret key and store it
 
```bash
aws secretsmanager put-secret-value \
  --secret-id djangoapp/django-secret-key \
  --secret-string "$(python3 -c 'import secrets; print(secrets.token_urlsafe(50))')"
```
 
### 3. Build and push the image
 
```bash
cd ~/projects/Djangoapp
ECR_URL=$(aws ecr describe-repositories --repository-names djangoapp \
  --query 'repositories[0].repositoryUri' --output text)
aws ecr get-login-password --region us-east-1 \
  | docker login --username AWS --password-stdin ${ECR_URL%/*}
docker build -t $ECR_URL:v1 .
docker push $ECR_URL:v1
```
 
### 4. Create everything else
 
```bash
cd infra/main
terraform plan        # expect "N to add, 0 to change, 0 to destroy"
terraform apply       # RDS takes 5–15 minutes
terraform output alb_url
```
 
### 5. Create the database tables and an admin
 
A fresh RDS instance has an empty `djangoapp` database with no tables. Starting the app doesn't create them; only `migrate` does. Run it once per rebuild (CD doesn't run migrations yet), then create an admin.
 
```bash
TASK=$(aws ecs list-tasks --cluster djangoapp --service-name djangoapp \
  --desired-status RUNNING --query 'taskArns[0]' --output text)
 
aws ecs execute-command --cluster djangoapp --task $TASK --container web \
  --interactive --command "python manage.py migrate"
 
aws ecs execute-command --cluster djangoapp --task $TASK --container web \
  --interactive --command "python manage.py createsuperuser"
```
 
### 6. Turn on CD
 
```bash
terraform -chdir=infra/main output github_deploy_role_arn   # must match AWS_DEPLOY_ROLE_ARN in cd.yml
gh variable set DEPLOY_ENABLED --body "true"
```
 
From now on, merging a pull request into `main` deploys it. See [testing CD](#testing-cd).
 
### Troubleshooting
 
| Symptom | Where to look | Usual cause |
|---|---|---|
| Task keeps stopping | ECS → service → Tasks → stopped task → **Stopped reason** | `CannotPullContainerError` (wrong tag, or no egress), or `unable to retrieve secret` (IAM or ARN) |
| Target is `unhealthy` | EC2 → Target Groups → Targets → reason | `/health/` returns 400 or 404 |
| App crashes on start | `aws logs tail /ecs/djangoapp --follow` | a wrong env var name, the database unreachable, or the TLS bundle missing |
| `execute-command` fails | the error message | Session Manager plugin missing, or the SSM agent not ready yet (wait a minute) |
 
---
 
## Accessing the database
 
RDS has only a private IP (`10.0.11.x` / `10.0.12.x`), in a private subnet, and `db-sg` only admits `app-sg`. So **only things inside the VPC can connect**, and a laptop can't reach it directly. SSM Session Manager is how an admin gets *inside* first, with no SSH, no bastion and no open ports.
 
```
Django task (inside VPC) ──direct, private network──────────────────────► RDS :5432
Laptop ──SSM──► ECS Exec shell INSIDE the task ──► the task connects ────► RDS :5432
Laptop localhost:15432 ══SSM tunnel══► task ─────────────────────────────► RDS :5432
Internet ──✖ no route, no public IP, db-sg blocks──✖                        RDS
```
 
| Who | How they reach RDS | SSM involved? |
|---|---|---|
| **Django app** | directly: the local VPC route, TLS `verify-full`, the password injected by ECS | ❌ no |
| **Admin, running Django commands** | **ECS Exec** into the task; the task makes the connection | ✅ yes |
| **Admin, using their own database tools** (`psql`, `pg_dump`) | an **SSM port-forwarding tunnel** through the task | ✅ yes |
| **Anyone on the internet** | ❌ not possible | — |
 
Requirements on the laptop: the AWS CLI, the **Session Manager plugin**, and an IAM identity allowed to call `ecs:ExecuteCommand`. On the AWS side: `enable_execute_command = true` on the ECS service, the `ssmmessages:*` permissions on the **task role**, and outbound 443 from `app-sg`.
 
### What I did: ECS Exec into the running task
 
```bash
TASK=$(aws ecs list-tasks --cluster djangoapp --service-name djangoapp \
  --desired-status RUNNING --query 'taskArns[0]' --output text)
 
# create the tables (this was the app's first connection to RDS)
aws ecs execute-command --cluster djangoapp --task $TASK --container web \
  --interactive --command "python manage.py migrate"
 
# create the admin account
aws ecs execute-command --cluster djangoapp --task $TASK --container web \
  --interactive --command "python manage.py createsuperuser"
 
# open a Django shell to inspect the database
aws ecs execute-command --cluster djangoapp --task $TASK --container web \
  --interactive --command "python manage.py shell"
```
 
Inside the Django shell:
 
```python
from django.db import connection
connection.introspection.table_names()          # the 10 tables, including accounts_user
 
from accounts.models import User
User.objects.values_list("id", "username", "email")   # rows written by sign-ups through the website
 
with connection.cursor() as c:                   # prove the connection is encrypted
    c.execute("SELECT ssl, version, cipher FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
    print(c.fetchone())                          # (True, 'TLSv1.3', 'TLS_AES_256_GCM_SHA384')
```
 
`python manage.py dbshell` doesn't work here, because the slim image doesn't include the `psql` client. The Django shell is used instead.
 
### Optional: an SSM tunnel to use `psql` from the laptop
 
This forwards a local port through the task to RDS. It's useful for `psql`, or for `pg_dump` / `pg_restore` when moving data.
 
```bash
TASK_ID=${TASK##*/}
RUNTIME_ID=$(aws ecs describe-tasks --cluster djangoapp --tasks $TASK \
  --query "tasks[0].containers[?name=='web'].runtimeId" --output text)
DB_HOST=$(terraform -chdir=infra/main output -raw db_endpoint)
 
# terminal 1: keep the tunnel open
aws ssm start-session \
  --target ecs:djangoapp_${TASK_ID}_${RUNTIME_ID} \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$DB_HOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"15432\"]}"
 
# terminal 2: connect through it (sudo apt install postgresql-client)
psql "host=localhost port=15432 dbname=djangoapp user=djangoapp sslmode=require"
```
 
The password is the RDS-managed secret (Secrets Manager → `rds!db-…` → **Retrieve secret value**). Type it at the prompt only; never save it in a file. Use `sslmode=require` through the tunnel: `verify-full` would fail, because the hostname is `localhost` rather than the RDS endpoint.
 
---
 
## Verification and experiments
 
<!-- Add screenshots to docs/screenshots/ and uncomment:
![Site running behind the ALB](docs/screenshots/site.png)
![ECS service: 1/1 tasks running on Fargate](docs/screenshots/ecs-service.png)
![Target group: healthy](docs/screenshots/target-health.png)
![Admin users list](docs/screenshots/admin-users.png)
![TLS check](docs/screenshots/tls-check.png)
![CI then CD on main](docs/screenshots/ci-cd-runs.png)
![CD run steps](docs/screenshots/cd-steps.png)
![ECR image tagged with the commit SHA](docs/screenshots/ecr-sha-tag.png)
-->
 
| Check | Result |
|---|---|
| End to end | A sign-up through the ALB wrote a row to `accounts_user` in RDS. The new user was visible in `/admin/`. |
| Database encryption | `pg_stat_ssl` reported `ssl = True`, `TLSv1.3`, `TLS_AES_256_GCM_SHA384` |
| Schema | `migrate` created all 10 tables, including the custom user table with `phone` and `profile_picture` |
| CD trigger | Merging PR #15 ran CI on `main`; when it passed, the `CD` workflow started by itself through `workflow_run` |
| CD login | GitHub assumed `djangoapp-github-deploy` through OIDC: no AWS keys stored in GitHub |
| CD deploy | CD #10 passed every step: built and pushed an image tagged with the commit SHA, registered `djangoapp:3` (Terraform had created `:2`), rolled the service onto it, and the old task drained |
| Visible change | A template change from "Welcome" to "Hello", merged through a pull request, appeared on the ALB URL without any manual AWS command |
 
### Self-healing experiment
 
I stopped the running task by hand (`aws ecs stop-task`) while watching the target group and polling `/health/`:
 
1. The task moved to `DEACTIVATING`. ECS **deregistered it from the target group first**, so the target went into `draining`, with a 30-second deregistration delay.
2. Because `desired_count = 1`, the ECS service launched a replacement automatically. It got a **new task ID and a new private IP**, which ECS registered in the target group by itself.
3. After two passing health checks, the new task became healthy, and the service event log recorded `has reached a steady state`.
 
**What survived:** users and sessions, because they live in RDS. **What didn't:** uploaded profile pictures, because they were on the old container's temporary disk. With a single task there's also a short window of `503` responses. Both findings are behind the roadmap items below.
 
---
 
## Tear down
 
```bash
# Optional: keep the data for next time
aws rds create-db-snapshot --db-instance-identifier djangoapp-db --db-snapshot-identifier djangoapp-demo-1
aws rds wait db-snapshot-available --db-snapshot-identifier djangoapp-demo-1
 
gh variable set DEPLOY_ENABLED --body "false"   # first, so CD doesn't try to deploy to a stack that's gone
 
cd infra/main
terraform destroy
terraform state list      # should print nothing
```
 
`skip_final_snapshot`, `deletion_protection = false`, ECR `force_delete` and `recovery_window_in_days = 0` on the secret are set so a teardown is complete and repeatable. **Don't** destroy `infra/bootstrap`, because it holds the state bucket.
 
To check that nothing is left:
 
```bash
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName' --output text   # empty
aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier' --output text      # empty
aws ec2 describe-vpcs --filters Name=tag:Project,Values=djangoapp --query 'Vpcs[].VpcId' --output text  # empty
```
 
Every resource carries `Project = djangoapp` and `ManagedBy = terraform` tags (from the provider's `default_tags`), which makes costs and leftovers easy to find.
 
---
 
## Cost
 
Approximate us-east-1 prices while the stack is running. I deploy, test, and destroy on the same day.
 
| Resource | Per hour | Per month (24/7) |
|---|---|---|
| ALB (plus 2 public IPv4 addresses) | ~$0.04 | ~$20–25 |
| Fargate task, 0.25 vCPU / 0.5 GB (plus 1 public IPv4) | ~$0.017 | ~$12.65 |
| RDS `db.t4g.micro` + 20 GB | ~$0.019 | ~$12–15 |
| Secrets Manager (2 secrets) | — | ~$0.80 |
| VPC, security groups, ECS cluster, IAM, ECR (small), logs (small) | free | free |
| **Total** | **~$0.07** | **~$50** |
 
A three-hour test session costs about **$0.20**. With the stack destroyed, the only thing left is the state bucket, which rounds to $0. An AWS Budget emails me if spending passes a set amount.
 
---
 
## Design decisions and trade-offs
 
| Decision | Why | Production alternative |
|---|---|---|
| **ECS Fargate** instead of EC2 | no servers to patch or scale; every task gets an isolated machine | ECS on EC2 is cheaper at large scale; EKS for many services |
| **ALB in front of the tasks** instead of DNS pointing at a task IP | task IPs change on every restart; the ALB adds a stable name, health checks, failover and rolling deploys | the same |
| **Tasks in public subnets with public IPs** instead of a NAT gateway | avoids ~$32/month for NAT. `app-sg` still only accepts traffic from the ALB. | private subnets + NAT gateway, or VPC endpoints |
| **SSM / ECS Exec** instead of a bastion host | no port 22, no SSH keys, access controlled and logged through IAM | the same |
| **Secrets Manager** for both secrets | RDS manages and rotates its own password; the Django key sits next to it with the same access pattern | the same, plus automated rotation handling |
| **`sslmode=verify-full`** to RDS | encrypts the connection *and* prevents impersonation | the same; also enforce `rds.force_ssl` explicitly |
| **Immutable ECR tags + commit-SHA tags** | a deployed tag can never be overwritten, and every running version maps to one commit; rollback means picking an older revision | the same |
| **GitHub OIDC** instead of IAM user access keys in GitHub | no long-lived secret to leak or rotate; credentials last 1 hour and only `main` of this repo can get them | the same |
| **Separate `cd.yml` triggered by `workflow_run`** | CI stays read-only and runs on pull requests; only CD has `id-token: write` and AWS access, and it only runs after CI passes on `main` | the same, often with a GitHub *environment* requiring approval for production |
| **`ignore_changes = [task_definition]`** on the service | Terraform owns the infrastructure, CD owns the app version, and a later `terraform apply` can't roll the app back | the same |
| **Migrations by hand for now** (ECS Exec), a one-off ECS task planned | a one-off task would use the exact new image, network and secrets, and fail the job visibly | run migrations *before* switching traffic, with backward-compatible schema changes |
| **`DEPLOY_ENABLED` repository variable** | the stack is destroyed between demos; the switch makes CD skip instead of fail | not needed for an always-on environment |
| **`desired_count = 1`, single-AZ RDS** | lowest cost | 2+ tasks across AZs and `multi_az = true` for zero-downtime failover |
| **Two Terraform root modules** | the state bucket must exist before the main state can be stored in it | the same pattern |
| **Health check in middleware** | answers before Django's host validation, which rejects the ALB's private-IP `Host` header | the same |
 
---
 
## Known limitations
 
- **HTTP only.** There's no certificate yet, so form data crosses the internet unencrypted. Only use test accounts.
- **Profile pictures are stored on the container's temporary disk.** They're lost when a task is replaced, and with more than one task they wouldn't be shared.
- **One task.** Replacing it causes about a minute of `503` responses.
- **CD doesn't run migrations yet.** A change that adds a model field needs a manual `migrate` through ECS Exec after the deploy.
- **Lint is temporarily non-blocking** (`continue-on-error: true` on the lint job) and **one Pillow CVE is ignored** in pip-audit (`--ignore-vuln`), because no fixed release existed when it was found. Both are marked `TEMP` in `ci.yml`.
- **No automatic rollback yet.** If a new version fails its health checks, the deploy step times out and the old task keeps running, but there's no deployment circuit breaker configured.
- **Re-running a CD run fails at the push step** if the image was already pushed, because ECR tags are immutable. Deploy by pushing a new commit.
- **Actions are pinned to version tags (`@v4`), not commit SHAs,** and some still target Node.js 20, which GitHub now warns is deprecated.
- **The CD image isn't scanned again.** CI's Trivy gate scans its own build of the same commit; CD rebuilds before pushing.
- **RDS rotates its password every 7 days.** Running tasks keep the password they started with, so long-running deployments need a redeploy after a rotation.
 
---
 
## Roadmap
 
- [x] **CD with GitHub OIDC:** `github-oidc.tf` + `cd.yml`. Build, push to ECR tagged with the commit SHA, rolling ECS deploy, no stored AWS keys. Tested live.
- [ ] **Migrations in CD:** add the one-off `run-task` migrate step (the role already allows it).
- [ ] **CI cleanup:** make lint blocking again after `ruff format`, drop the Pillow `--ignore-vuln` once a fix ships, update actions off Node.js 20, and add `actionlint` to CI.
- [ ] **Safer CD:** deployment circuit breaker with automatic rollback, actions pinned to commit SHAs, a GitHub *environment* with required approval, and pushing the exact image CI scanned instead of rebuilding.
- [ ] **S3 for media:** a private bucket, task-role access, `django-storages`, and signed URLs. Optionally, a free S3 gateway VPC endpoint.
- [ ] **HTTPS:** a domain, an ACM certificate, a 443 listener, an HTTP → HTTPS redirect, and Django's secure-cookie and HSTS settings (including `SECURE_PROXY_SSL_HEADER` behind the ALB).
- [ ] **High availability:** `desired_count = 2`, a deployment circuit breaker with rollback, and `multi_az` RDS.
- [ ] **Data between rebuilds:** an optional `db_snapshot_id` variable for restoring RDS from a snapshot.
- [ ] **Monitoring:** CloudWatch alarms (unhealthy targets, 5xx errors) with SNS email alerts.
- [ ] **Terraform in CI:** `fmt`, `validate` and `plan` on pull requests, plus Checkov or tfsec.
- [ ] **Secret value through Terraform without state exposure:** write-only arguments (`secret_string_wo`) instead of the CLI step.
 
---
 
## Problems I hit and how I fixed them
 
| Problem | How I found it | Fix |
|---|---|---|
| CD failed with `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The role ARN and trust policy looked right, so I checked **CloudTrail** for the failed `AssumeRoleWithWebIdentity` event. Its `userName` showed the `sub` GitHub really sent: `repo:myuphan@208054461/Djangoapp@1453182016:ref:refs/heads/main`, with numeric owner and repo IDs. | Updated the `sub` condition in `github-oidc.tf` to that exact string, applied, and re-ran the failed run. |
| The `CD` workflow appeared under its file path and failed in 0 seconds on every push | GitHub couldn't parse the file; `actionlint` and the run page pointed at the lines | Fixed YAML mistakes: `id:render` → `id: render`, `${{ IMAGE_URI }}` → `${{ env.IMAGE_URI }}`, and inconsistent indentation under `with:` |
| CI started failing on a pull request that only changed a template | `gh run view --log-failed` | **pip-audit**: a new Pillow CVE had been published with no fixed version yet, so it was ignored temporarily with a note. **Ruff**: import spacing and formatting in two files. |
| `createsuperuser` crashed with `relation "accounts_user" does not exist` | the traceback; Django also warned about 19 unapplied migrations | A rebuilt RDS starts empty, so run `migrate` first. The error also proved SSM, networking, TLS and the password all worked. |
| `put-secret-value` returned `ResourceNotFoundException` | the CLI's region | The AWS CLI was set to us-east-2; set it to us-east-1 |
 
---
 
## What I learned
 
- How a request really travels: DNS, the ALB listener, the target group, the task's IP, gunicorn, Django middleware, then the database over TLS.
- The difference between the **execution role** (ECS starting the task) and the **task role** (the running app), and why the app shouldn't hold the execution role's permissions.
- Security groups as **identity-based** network rules, which is what makes changing container IPs a non-issue.
- **Declarative reconciliation:** you declare the desired state, and ECS and Terraform make reality match it. I watched self-healing happen live.
- **OIDC federation:** GitHub signs a short-lived token about *which repo and branch* is running, and AWS STS trades it for 1-hour credentials only if the role's trust policy matches. No keys to store or rotate.
- **Reading the evidence instead of guessing:** CloudTrail showed the exact OIDC claim AWS rejected; `gh run view --log-failed` and `actionlint` pointed straight at broken lines.
- **Separating infrastructure from releases:** Terraform builds the platform; CD ships versions into it. `ignore_changes` keeps the two from fighting.
- **Stateless containers:** anything that must survive a restart belongs outside the container: RDS for data, S3 for files, CloudWatch for logs.
- Small details that break deployments: an env var name typo (`SECRECT`) that silently fell back to an insecure key, a Terraform `=` missing in `required_providers`, the AWS CLI pointed at the wrong region, and leftover stopped EC2 instances quietly billing for their disks.
 
---
 
*Built by [My Phan](https://myuphan.github.io/my-website), career changer moving from operations into software and cloud engineering · AWS Certified Solutions Architect – Associate*
 