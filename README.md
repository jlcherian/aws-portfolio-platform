# aws-portfolio-platform

A highly available, containerized web application on AWS, built entirely with Terraform and deployed through GitHub Actions.

## What this builds

- **VPC** across 2 Availability Zones, with public and private subnets
- **Internet gateway** for public traffic and a **NAT gateway** so private resources can reach out without being reachable
- **Custom domain and HTTPS**: `app.cloudpfbuildguide.click` in Route 53, with a free ACM certificate validated through DNS
- **Application Load Balancer** in the public subnets, the only internet-facing entry point. It serves HTTPS (TLS 1.2 and 1.3) on port 443 and redirects HTTP on port 80 to HTTPS
- **ECS Fargate service** running the app as containers (min 2, max 4) in the private subnets, scaling on CPU, with automatic rollback of failed deploys
- **ECR repository** for the app's Docker images, with vulnerability scanning on every push and a lifecycle policy that keeps the last 10 images
- **Auto Scaling group** of EC2 web servers (Phase 1), still built but no longer receiving traffic now that ECS handles it
- **RDS MySQL** in the private subnets, with the password generated and stored in Secrets Manager
- **Monitoring and alerts**: CloudWatch alarms for server errors, slow responses and high CPU, a CloudWatch dashboard, and email alerts through SNS
- **Automatic security fix**: if anyone opens SSH (port 22) to the whole internet, CloudTrail, EventBridge and a Lambda function remove the rule within a minute and email who did it
- **Security group chaining**: internet → ALB → app → database, each layer only trusting the one in front

## Architecture

    Internet
       |
    [ Route 53 ]                 app.cloudpfbuildguide.click → alias record → ALB
       |
    [ ALB ]                      public subnets (us-east-1a, us-east-1b)
       |  port 80: 301 redirect to HTTPS
       |  port 443: TLS with the ACM certificate, then listener rule: all paths → ECS target group
       |
    [ Fargate task ] [ Fargate task ]   private subnets, ECS service, autoscaling 2-4
       |
    [ RDS MySQL ]                private subnets

    GitHub Actions → ECR (image) → ECS (new task definition) → rolling deploy

## Repo layout

| Folder | Purpose |
| --- | --- |
| `bootstrap/` | Creates the S3 bucket that stores Terraform state (run once) |
| `global/` | Account-wide resources: GitHub OIDC role, ECR repository, SNS alerts topic, CloudTrail trail, and the SSH auto-fix Lambda |
| `app/` | Flask app and its Dockerfile |
| `modules/network` | VPC, subnets, gateways, route tables |
| `modules/compute` | ALB, launch template, Auto Scaling group |
| `modules/certificate` | Looks up the Route 53 hosted zone, requests the ACM certificate, and validates it through DNS |
| `modules/database` | RDS MySQL, subnet group, security group |
| `modules/monitoring` | CloudWatch alarms (5xx, response time, CPU) and the dashboard |
| `modules/ecs` | ECS cluster, task definition, service, target group, autoscaling, IAM roles, logs |
| `envs/dev` | Wires the modules together for the dev environment |
| `.github/workflows` | Terraform plan, Terraform apply, and app deploy pipelines |

## Proof it works

**Phase 1:** the load balancer spreads traffic across both Availability Zones:

![Response from the web server in us-east-1a](docs/images/hello-az-a.png)
![Response from the web server in us-east-1b](docs/images/hello-az-b.png)

**Phase 3:** the app running on ECS Fargate, deployed by the pipeline:

![App running on ECS Fargate](docs/images/ecs-app.png)

**Phase 3:** a deliberately broken deploy. The new containers crashed on startup, the ECS deployment circuit breaker stopped the rollout and rolled back automatically, and the site stayed up the whole time:

![ECS events showing the failed deployment and successful rollback](docs/images/ecs-rollback.png)

**Phase 4:** the app on its own domain over HTTPS, with a certificate verified by Amazon and the connection encrypted with TLS 1.3:

![Browser page info showing the Amazon certificate and TLS 1.3](docs/images/https-certificate.png)

**Phase 4:** plain HTTP is redirected to HTTPS with a 301:

![curl showing a 301 redirect from HTTP to HTTPS](docs/images/http-redirect.png)

**Phase 5:** a test that set off the 5xx alarm on purpose. Eleven server errors in 5 minutes tripped the alarm and sent an email:

![CloudWatch alarm email for the 5xx alarm](docs/images/alarm-5xx-email.png)

**Phase 5:** SSH opened to the whole internet on a test security group was removed automatically within a minute, with an email naming who did it:

![Auto-fix email saying SSH was closed and who opened it](docs/images/ssh-autofix-email.png)
![The security group has no rules left after the auto-fix](docs/images/ssh-autofix-revoked.png)

**Phase 5:** the CloudWatch dashboard during the test, showing the request spike and the 11 server errors:

![CloudWatch dashboard with requests, 5xx errors, response time, and ECS CPU and memory](docs/images/cloudwatch-dashboard.png)

The full write-up of these tests is in [docs/incident-001.md](docs/incident-001.md).

## How to deploy

Infrastructure changes go through pull requests (see the CI/CD section below). For a local run:

    cd envs/dev
    terraform init
    terraform plan
    terraform apply
    terraform destroy   # when finished, to avoid charges

## The app and its container

`app/` holds a small Flask app with a `/` page and a `/health` endpoint, served by gunicorn on port 8080.

The Dockerfile:

- Starts from `python:3.12-slim` to keep the image small
- Installs dependencies before copying the code, so Docker's layer cache skips the install when only the code changes
- Uses `pip install --no-cache-dir` so pip's download cache isn't baked into the image
- Runs as a non-root `appuser`, which limits the damage if the app were ever compromised
- Is built for `linux/amd64`, matching the x86 Fargate platform set in the task definition

## Running on ECS Fargate

| Piece | Setting | Why |
| --- | --- | --- |
| Task size | 0.25 vCPU, 512 MB | Smallest Fargate size, enough for this app |
| Networking | `awsvpc`, private subnets, no public IP | Each task gets its own IP and is only reachable through the ALB |
| Security group | Port 8080 only from the ALB's security group | Same least-privilege chaining as the EC2 tier |
| Target group | `target_type = "ip"`, health check on `/health` | The ALB routes straight to each container's IP |
| Desired count | 2, autoscaling 2-4 on 50% average CPU | Always one spare, never runaway costs |
| Circuit breaker | Enabled with rollback | A deploy that can't become healthy is rolled back automatically |
| Execution role | `AmazonECSTaskExecutionRolePolicy` | Lets ECS pull from ECR and write to CloudWatch Logs |
| Task role | No permissions | The app doesn't call AWS, so it gets nothing |
| Logs | CloudWatch Logs, 14-day retention | Crash output survives after a container is gone |

Terraform creates the service, then `lifecycle { ignore_changes = [task_definition, desired_count] }` hands those two settings over to the deploy pipeline and the autoscaler, so a later `terraform apply` never rolls back the app or undoes scaling.

## Domain and HTTPS

| Piece | Setting | Why |
| --- | --- | --- |
| Hosted zone | Read with a `data` block, never created by Terraform | The zone came with the domain registration, so `terraform destroy` can't delete it |
| Certificate | ACM, DNS validation, `create_before_destroy` | Free, renews itself, and a replacement is issued before the old one is removed so HTTPS never drops |
| Validation | Terraform writes the validation record, then waits in `aws_acm_certificate_validation` until the certificate is issued | The listener is only built once the certificate is ready |
| HTTPS listener | Port 443, `ELBSecurityPolicy-TLS13-1-2-2021-06` | Only TLS 1.2 and 1.3 are accepted. The ALB terminates TLS, so the containers never handle certificates |
| HTTP listener | Port 80, 301 redirect to HTTPS | Nobody is left on an unencrypted connection |
| DNS record | Alias A record pointing at the ALB | Follows the ALB's changing IP addresses, and alias lookups are free |

## Monitoring and automatic response

| Piece | Setting | Why |
| --- | --- | --- |
| Alerts topic | SNS `portfolio-alerts` in `global/`, email subscription | One place every alert goes. It lives outside dev, so tearing dev down never needs the email confirmed again |
| 5xx alarm | `HTTPCode_Target_5XX_Count`, sum over 5 min, 5 or more | Catches the app failing requests. `notBreaching` keeps it quiet when there's no traffic |
| Slow responses alarm | `TargetResponseTime` p90 over 5 min, above 1 second | p90 catches slowness an average would hide |
| CPU alarm | ECS `CPUUtilization` average, above 80% for 2 periods | Waits 10 minutes so short spikes during deploys don't page anyone |
| OK actions | Every alarm also emails on recovery | You know when an incident is over, not just when it started |
| Dashboard | Requests, 5xx, p90 response time, ECS CPU and memory | One screen for the app's health, kept in Terraform |
| CloudTrail | Multi-region trail, log file validation, logs expire after 30 days | The audit log, and the event source for the auto-fix |
| SSH auto-fix | EventBridge rule on `AuthorizeSecurityGroupIngress`, then a Python Lambda | Removes any rule that opens port 22 (or all traffic) to `0.0.0.0/0`, then emails the security group and who changed it |
| Lambda permissions | Only `ec2:RevokeSecurityGroupIngress` and `sns:Publish` on the alerts topic | Least privilege: it can close rules but never open them |

## Tagging standard

Every resource is tagged with:

| Key | Value |
| --- | --- |
| Project | aws-portfolio-platform |
| Environment | dev or prod |
| Owner | joel |

## CI/CD pipeline (GitHub Actions + OIDC)

Every change to this repo goes through a pull request. Nobody runs `terraform apply` from a laptop.

```
Infrastructure:
branch → PR → Terraform Plan (fmt, validate, Checkov, plan → PR comment)
       → merge to main (blocked until plan passes)
       → Terraform Apply (pauses for approval on the dev environment)
       → AWS

Application:
change in app/ → PR → merge to main
       → App deploy (pauses for approval)
       → build image tagged with the commit SHA and latest → push to ECR
       → new task definition revision → ECS rolling deploy
       → wait until the service is stable (fails if ECS rolls back)
```

| Workflow | Trigger | What it does |
|---|---|---|
| `terraform-plan.yml` | Pull request to `main` | Logs in to AWS via OIDC, checks formatting, validates, runs a Checkov security scan, and posts the Terraform plan as a PR comment |
| `terraform-apply.yml` | Merge to `main` touching `envs/dev/` or `modules/`, or the manual **Run workflow** button | Waits for a required reviewer, then applies (or destroys) the dev environment |
| `app-deploy.yml` | Merge to `main` touching `app/`, or the manual **Run workflow** button | Builds and pushes the image, renders a new task definition with it, and deploys it to ECS |

**Why each image gets two tags:** the commit SHA tag never moves, so every deploy traces back to the exact commit that built it, and rolling back means pointing ECS at an earlier SHA. The `latest` tag always points at the newest image, so a fresh `terraform apply` of the dev environment starts from an image that still exists.

**Lesson learned:** after one rebuild, every task failed with `CannotPullContainerError` because the image Terraform referenced had been deleted. Docker's provenance attestations were adding three entries to ECR per push, so the keep-the-last-10 lifecycle rule expired it early. The pipeline now builds with `--provenance=false` (one entry per push), and Terraform points at `latest` instead of a fixed old tag.

**Security choices**

- **No stored AWS keys.** GitHub Actions assumes the `github-actions-terraform` IAM role through OIDC and gets short-lived credentials for each run (`global/github-oidc.tf`).
- **Locked-down trust policy.** The role trusts only tokens for `sts.amazonaws.com` from this repository, matched by GitHub's owner and repo IDs, so a deleted-and-recreated repo with the same name can't assume it.
- **Branch protection on `main`.** Changes need a pull request, and the `plan` check must pass before merging. No bypassing.
- **Approval gate.** The `dev` environment requires a reviewer and only accepts deployments from `main`.
- **One run at a time.** `concurrency` groups stop two applies, or two deploys, from colliding.
- **Image scanning.** ECR scans every pushed image for known vulnerabilities (CVEs).
- **Known tradeoff:** the pipeline role uses `AdministratorAccess` to keep the portfolio simple. In production I'd scope it to only the services Terraform and the deploy need (least privilege).

**Account-wide resources** live in `global/` with their own state key (`global/terraform.tfstate`), so tearing down dev never removes the OIDC role the pipeline needs or the images in ECR.

## What I'd do next

- Remove the Phase 1 EC2 Auto Scaling group now that ECS serves all traffic
- Switch Fargate to ARM (Graviton) for about 20% lower cost, building the image for `linux/arm64`
- Scope the pipeline role down from `AdministratorAccess`