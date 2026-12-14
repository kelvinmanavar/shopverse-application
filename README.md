# ShopVerse - Full-Stack E-Commerce Application

A production-ready, DevSecOps-hardened 3-tier e-commerce web application built with React, Go (Fiber), and MySQL, deployed on AWS EKS via Helm charts.

<img width="1672" height="941" alt="shopverseThumbnail" src="https://github.com/user-attachments/assets/d5a509e8-5dec-4fc3-9c45-b33d5db72766" />



## Architecture:

```
                    Internet (HTTPS)
                          |
              +-----------v------------+
              | Gateway (Gateway API)  |   ALB via AWS Load Balancer Controller (k8s/gateway/)
              +-----------+------------+
                          |  HTTPRoute (this repo's Helm chart)
            +-------------+--------------+
            |                            |
     /api/*, /health                    /*
            |                            |
   +--------v---------+       +----------v-----------+
   | Backend Service  |       | Frontend Service     |
   | Go + Fiber :8080 |       | React + nginx :80    |
   | ClusterIP        |       | ClusterIP            |
   +--------+---------+       +----------------------+
            |
            |  DB credentials + JWT secret synced from
            |  AWS Secrets Manager by External Secrets Operator
   +--------v---------+
   | Amazon RDS MySQL |   managed by the infra repo
   +------------------+
```

| Environment | Hostname              | EKS cluster | ECR repositories                                              | Deploys                  |
|-------------|-----------------------|-------------|---------------------------------------------------------------|--------------------------|
| dev         | `dev.kmanavar.online` | dev         | `app-dev-shopverse-frontend`, `app-dev-shopverse-backend`     | Automatically on `main`  |
| prod        | `kmanavar.online`     | prod        | `app-prod-shopverse-frontend`, `app-prod-shopverse-backend`   | After manual approval    |

## Tech Stack

| Layer    | Technology                                           |
|----------|------------------------------------------------------|
| Frontend | React 18, TailwindCSS, Vite, nginx                   |
| Backend  | Go 1.27, Fiber, GORM, JWT                            |
| Database | Amazon RDS for MySQL                                 |
| Platform | AWS EKS, ECR, Gateway API, External Secrets Operator |
| CI/CD    | GitHub Actions (OIDC), Helm 4, Trivy                 |
| IaC      | Terraform, in the separate infra repo                |

## API Endpoints

| Method | Endpoint            | Auth     | Description             |
|--------|---------------------|----------|-------------------------|
| POST   | /api/auth/register  | No       | Register new user       |
| POST   | /api/auth/login     | No       | Login, returns JWT      |
| GET    | /api/products       | No       | List products           |
| GET    | /api/products/:id   | No       | Get single product      |
| POST   | /api/products       | JWT      | Create product (admin)  |
| GET    | /api/cart           | JWT      | Get user's cart         |
| POST   | /api/cart           | JWT      | Add item to cart        |
| PUT    | /api/cart/:id       | JWT      | Update cart item qty    |
| DELETE | /api/cart/:id       | JWT      | Remove cart item        |
| GET    | /api/orders         | JWT      | Get user's orders       |
| POST   | /api/orders         | JWT      | Place order from cart   |
| GET    | /health             | No       | Health check            |

---

## Local Development

### Prerequisites
- Docker & Docker Compose
- Node.js 22+ (for frontend dev)
- Go 1.26+ (for backend dev)

### Quick Start with Docker Compose

```bash
# Clone the repo
git clone <repo-url> && cd shopverse

# Start all services
docker compose up --build

# Access the app
# Frontend: http://localhost:3000
# Backend:  http://localhost:8080/health  (API only, "/" returns 404)
```

### Run Frontend Individually (Hot Reload)

```bash
cd frontend
npm ci
npm run dev
# Runs on http://localhost:3000 with proxy to backend
```

### Run Backend Individually

```bash
cd backend
# Start only the database from docker-compose
docker compose up -d mysql
DB_HOST=localhost DB_USER=shopverse DB_PASSWORD=shopverse123 DB_NAME=shopverse go run ./cmd/main.go
```

---

## Deployment to AWS EKS (GitHub Actions)

The infrastructure (VPC, EKS clusters, RDS, ECR, OIDC roles) is created by the separate infra repo. The shared Gateway is set up once per cluster from this repo ([docs/gateway-api.md](docs/gateway-api.md)). The pipeline builds the application and deploys it with Helm.

```
pull request  ->  CI: Go vet/test, frontend lint/build, Helm lint, image build + Trivy scan
push to main  ->  CI  ->  dev (automatic)  ->  prod (waits for approval)
```

- Images are built and scanned **once**. Dev receives the scanned images. Prod receives a copy of the same dev images, tagged with the same git SHA.
- GitHub Actions signs in to AWS with **OIDC**. There are no AWS access keys in GitHub.
- A failed Helm upgrade rolls back automatically, and each deploy ends with a smoke test against the public hostname.

| Workflow | File | Purpose |
|----------|------|---------|
| CI | [.github/workflows/ci.yaml](.github/workflows/ci.yaml) | Runs on PRs. CD also calls it. |
| CD | [.github/workflows/cd.yaml](.github/workflows/cd.yaml) | `main` -> dev -> prod |
| Deploy environment | [.github/workflows/deploy-env.yaml](.github/workflows/deploy-env.yaml) | Reusable: push or promote images, `helm upgrade`, smoke test |

**One-time setup:**
- [docs/gateway-api.md](docs/gateway-api.md): Gateway API, AWS Load Balancer Controller, ACM certificate, and Route 53 DNS on each cluster
- [docs/cicd.md](docs/cicd.md): GitHub Environments and variables, EKS access entries, RBAC, Secrets Manager, IAM

### Check a deployment

```bash
aws eks update-kubeconfig --name <cluster-name> --region <region>

kubectl -n shopverse get deploy,pods,svc,httproute
kubectl -n shopverse get externalsecret,secretstore   # STATUS should be SecretSynced / Valid
helm -n shopverse history shopverse
```

### Roll back

```bash
helm -n shopverse history shopverse
helm -n shopverse rollback shopverse <REVISION> --wait
```

Or re-run the CD workflow for an older commit (Actions > CD > Run workflow), which redeploys that commit's image.

### Scale

Replica counts are in `helm/shopverse/values-dev.yaml` and `values-prod.yaml`. Change them there and merge to `main`. A `kubectl scale` change is overwritten by the next deploy.

---

## Querying the Database

The database runs on Amazon RDS, and the app reads its credentials from the `shopverse-secret` Kubernetes Secret, which External Secrets Operator syncs from Secrets Manager. To open a MySQL shell, start a temporary client pod inside the cluster. The cluster can reach RDS; your laptop usually can't.

```bash
kubectl -n shopverse run mysql-client --rm -it --restart=Never --image=mysql:8.0 \
  --overrides='{"spec":{"containers":[{"name":"mysql-client","image":"mysql:8.0","stdin":true,"tty":true,
    "command":["sh","-c","MYSQL_PWD=\"$DB_PASSWORD\" exec mysql -h \"$DB_HOST\" -P \"$DB_PORT\" -u \"$DB_USER\" \"$DB_NAME\""],
    "envFrom":[{"configMapRef":{"name":"shopverse-config"}},{"secretRef":{"name":"shopverse-secret"}}]}]}}'
```

The pod reads the host from the `shopverse-config` ConfigMap and the credentials from `shopverse-secret`, so the password never shows up in your terminal or shell history. Running this needs permission to create and attach to pods. The CI deploy role doesn't have that permission, so use an admin or operator role.

---

## Project Structure

```
shopverse/
├── frontend/                    # React + TailwindCSS (Vite), served by nginx
│   ├── src/                     # App.jsx, main.jsx, pages/, components/
│   ├── Dockerfile               # Node 22 build -> nginx
│   └── nginx.conf               # SPA routing + /api proxy to shopverse-backend-svc
├── backend/                     # Go + Fiber REST API
│   ├── cmd/main.go              # Entry point, routes
│   ├── internal/                # handlers, models, database (migrations + seed), middleware (JWT)
│   └── Dockerfile               # Go build -> distroless (non-root)
├── helm/shopverse/              # Helm chart
│   ├── Chart.yaml               # Chart metadata
│   ├── values.yaml              # Shared defaults
│   ├── values-dev.yaml          # Dev overrides (dev.kmanavar.online)
│   ├── values-prod.yaml         # Prod overrides (kmanavar.online)
│   └── templates/
│       ├── _helpers.tpl             # Shared template helpers
│       ├── configmap.yaml           # DB host/port/name, CORS origin
│       ├── external-secret.yaml     # ServiceAccount (IRSA) + SecretStore + ExternalSecret
│       ├── serviceaccount.yaml      # Application ServiceAccount
│       ├── backend-deployment.yaml
│       ├── backend-service.yaml     # ClusterIP
│       ├── frontend-deployment.yaml
│       ├── frontend-service.yaml    # ClusterIP
│       ├── httproute.yaml           # Gateway API routing
│       ├── hpa.yaml                 # HorizontalPodAutoscalers (when autoscaling is enabled)
│       ├── pdb.yaml                 # PodDisruptionBudgets (when replicas > 1)
│       ├── networkpolicy.yaml       # Default-deny plus allow rules (when enabled)
│       └── servicemonitor.yaml      # Prometheus ServiceMonitor (when metrics are enabled)
├── k8s/bootstrap/
│   └── deployer-rbac.yaml       # One-time: namespace + least-privilege RBAC for CI
├── k8s/gateway/
│   └── gateway.yaml             # One-time: GatewayClass, Gateway (ALB), HTTP->HTTPS redirect
├── monitoring/                  # Metrics, logs and alerting stack (see monitoring.md)
│   ├── install.sh               # Installs the stack on one cluster, step by step
│   ├── kps-values.yaml          # kube-prometheus-stack values
│   ├── kps-values-dev.yaml      # Dev overrides (shorter retention)
│   ├── loki-values.yaml         # Loki (logs, S3 storage)
│   ├── alloy-values.yaml        # Alloy log collector
│   ├── yace-values.yaml         # YACE (CloudWatch exporter)
│   ├── external-secrets.yaml    # Grafana admin + Slack webhook from Secrets Manager
│   ├── alert-rules.yaml         # PrometheusRule alerts
│   ├── probe.yaml               # Blackbox probe for /health
│   └── grafana-route.yaml       # Optional public Grafana route (dev only)
├── .github/workflows/
│   ├── ci.yaml                  # PR checks; called by CD
│   ├── cd.yaml                  # main -> dev -> prod (approval)
│   └── deploy-env.yaml          # Reusable per-environment deploy
├── docs/
│   ├── gateway-api.md           # One-time Gateway API / ALB / TLS / DNS setup
│   └── cicd.md                  # One-time CI/CD + cluster setup
├── monitoring.md                # Monitoring design and setup guide
├── MANUAL-STEPS.md              # Manual steps done on the bastion and cluster (dev)
├── docker-compose.yml           # Local development (includes a local MySQL)
├── ShopVerse.mp4                # Demo video
├── LICENSE
└── README.md
```

## Troubleshooting

The deploy job prints pods, events, ExternalSecret status, and backend logs when it fails. The common causes:

| Symptom | Likely cause | Check |
|---------|--------------|-------|
| `configure-aws-credentials` fails: *Not authorized to perform sts:AssumeRoleWithWebIdentity* | The role's trust policy doesn't match this repo or environment | Trust policy `sub` must be `repo:<owner>/<repo>:environment:dev` (or `:prod`) |
| `helm upgrade` fails with *forbidden* | Missing EKS access entry or RBAC | `docs/cicd.md` steps 3–4 |
| Backend pods stuck in `CreateContainerConfigError` | `shopverse-secret` hasn't been synced yet | `kubectl -n shopverse describe externalsecret shopverse-secret` |
| ExternalSecret `SecretSyncedError` | IRSA role can't read the secret, or the secret name is wrong | `vars.SECRETS_ROLE_ARN`, `vars.RDS_SECRET_NAME`, IAM policy |
| Backend logs `Database connection attempt ... failed` | RDS security group doesn't allow the EKS nodes/pods on 3306 | Infra repo security groups |
| Smoke test fails but pods are Ready | HTTPRoute not accepted by the Gateway, or DNS/TLS not set up | `kubectl -n shopverse describe httproute shopverse` (look at `status.parents`) |
| Backend errors after a few days, `Access denied for user` | RDS rotated the password; running pods still have the old one | Restart backend, or install Reloader (see `docs/cicd.md`) |

---
## Reference Video


https://github.com/user-attachments/assets/1b536df8-30a0-4a27-9b31-f4e889673f13


---

## License

MIT
