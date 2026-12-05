# Monitoring Setup for EKS: Metrics and Logs

Production-grade, cost-efficient monitoring for a 3-tier e-commerce app (React, Go Fiber, MySQL) on **Amazon EKS**, exposed through the **AWS Load Balancer Controller (LBC) with Gateway API**.

Scope: **metrics, logs and alerting**. Traces are deferred (see [Section 15](#15-deferred-items)).

> Chart values, metric names and CRD fields change between versions. Where this guide says "verify", check the chart's `values.yaml` or the project docs for the version you pin. Replace every `<placeholder>` with your own value.

> **ShopVerse repo notes.** Ready-to-use values files are in [`monitoring/`](monitoring/) (`kps-values*.yaml`, `loki-values.yaml`, `alloy-values.yaml`, `yace-values.yaml`, `probe.yaml`, `alert-rules.yaml`, `external-secrets.yaml`). Use them instead of the inline copies below.
> - Run one stack per cluster (dev, prod). Dev adds `-f monitoring/kps-values-dev.yaml`.
> - The database is RDS, so use Option A in Section 8 (the YACE file already has an `AWS/RDS` job). Skip the MySQL exporter.
> - Section 12 is implemented: the backend serves `/metrics` (`fiberprometheus`, `service="shop-api"`), and the Helm chart has a ServiceMonitor plus a NetworkPolicy rule for Prometheus. Enable with `metrics.enabled=true` only after kube-prometheus-stack is installed (the ServiceMonitor CRD must exist).
> - Grafana and Slack secrets come from External Secrets Operator (`monitoring/external-secrets.yaml`), not `kubectl create secret`.
> - Do not label the `monitoring` namespace with `shopverse.io/gateway-access`. Keep Grafana off the public Gateway.

---

## 1. Architecture and tool map

```
Pods / Nodes / ALB / MySQL ─► Prometheus ─► Alertmanager ─► Slack / Email
                                  │
Container stdout ─► Alloy ─► Loki (S3)
                                  │
                 Grafana ◄────────┴── metrics + logs in one UI
```

| Purpose | Tool | Installed via |
|---|---|---|
| Metrics, alert rules, dashboards | kube-prometheus-stack (Prometheus, Prometheus Operator, Alertmanager, Grafana, node-exporter, kube-state-metrics) | Helm |
| `kubectl top` and HPA data | Metrics Server | EKS add-on |
| ALB / target group metrics | yet-another-cloudwatch-exporter (YACE) | Helm |
| LBC controller health | ServiceMonitor on the LBC controller | Helm values |
| Database metrics | RDS: CloudWatch + Performance Insights. In-cluster MySQL: prometheus-mysql-exporter | AWS console / Helm |
| Uptime probes | prometheus-blackbox-exporter | Helm |
| Log collection | Grafana Alloy (DaemonSet) | Helm |
| Log storage | Loki, backed by S3 | Helm |
| App-level metrics | `fiberprometheus` middleware + ServiceMonitor | Code (4 lines) + Helm chart |
| Persistent volumes | EBS CSI driver, gp3 StorageClass | EKS add-on + manifest |

**Do not** install the EKS add-ons for Kube State Metrics or Prometheus Node Exporter. kube-prometheus-stack already includes both, and running both copies duplicates metrics.

---

## 2. Order of work

1. AWS prerequisites (Section 4): EBS CSI driver, S3 bucket, IRSA role, gp3 StorageClass
2. Metrics Server and kube-prometheus-stack (Sections 5-6)
3. ALB metrics, LBC metrics, database metrics, uptime probes (Sections 7-9)
4. Loki and Alloy (Sections 10-11)
5. App metrics (Section 12)
6. Alerts, Grafana access, dashboards (Sections 13-14)
7. Verification (Section 16)

---

## 3. Tooling and variables

Required CLIs: `aws`, `kubectl`, `helm`, and (recommended) `eksctl`.

Set these once in your shell and reuse them in the commands below:

```bash
export CLUSTER=<cluster-name>
export REGION=<aws-region>              # e.g. ap-south-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export LOKI_BUCKET=<globally-unique-bucket-name>   # e.g. mycompany-shop-loki-logs
```

Add the Helm repositories:

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update
```

---

## 4. AWS prerequisites

These four items are the AWS-side foundation. Do them before installing any chart.

### 4.0 Associate the IAM OIDC provider (needed for IRSA)

IRSA (IAM Roles for Service Accounts) lets a Kubernetes service account assume an IAM role, so pods get AWS permissions without static access keys. It requires an OIDC provider for the cluster.

```bash
# Check whether the cluster already has an OIDC issuer URL
aws eks describe-cluster --name $CLUSTER --region $REGION \
  --query "cluster.identity.oidc.issuer" --output text

# Create/associate the IAM OIDC provider (safe to re-run)
eksctl utils associate-iam-oidc-provider --cluster $CLUSTER --region $REGION --approve
```

> **Alternative: EKS Pod Identity.** AWS now also offers Pod Identity (the `eks-pod-identity-agent` add-on plus `aws eks create-pod-identity-association`). It needs no OIDC provider and no annotations on service accounts. This guide uses IRSA because it works everywhere and is widely documented. If you prefer Pod Identity, the IAM policies below stay the same and only the trust policy and association step change.

### 4.1 Install the EBS CSI driver add-on

**Why:** Prometheus, Alertmanager and Grafana need persistent volumes. The EBS CSI driver is what turns a PersistentVolumeClaim into an EBS volume. Without it, PVCs stay in `Pending`.

> **EKS Auto Mode:** the EBS CSI driver is built in. Skip this section and use the StorageClass note in 4.4.

**Step 1: create an IAM role for the driver** (IRSA, using the AWS-managed policy):

```bash
eksctl create iamserviceaccount \
  --name ebs-csi-controller-sa \
  --namespace kube-system \
  --cluster $CLUSTER \
  --region $REGION \
  --role-name AmazonEKS_EBS_CSI_DriverRole \
  --role-only \
  --attach-policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy \
  --approve
```

**Step 2: install the add-on and attach the role:**

```bash
aws eks create-addon \
  --cluster-name $CLUSTER \
  --region $REGION \
  --addon-name aws-ebs-csi-driver \
  --service-account-role-arn arn:aws:iam::${ACCOUNT_ID}:role/AmazonEKS_EBS_CSI_DriverRole
```

*(Console path: EKS → Clusters → your cluster → Add-ons → Get more add-ons → Amazon EBS CSI Driver → choose the IAM role.)*

**Step 3: verify:**

```bash
aws eks describe-addon --cluster-name $CLUSTER --region $REGION \
  --addon-name aws-ebs-csi-driver --query "addon.status"     # expect ACTIVE
kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-ebs-csi-driver
```

If you use **KMS-encrypted EBS volumes**, the driver's role also needs KMS permissions on that key (see the AWS EBS CSI driver docs).

### 4.2 Create the S3 bucket for Loki, with a lifecycle rule

**Why:** Loki stores log chunks and index files in S3. It is far cheaper than EBS at scale and survives pod or node loss.

**Step 1: create the bucket** (private, encrypted):

```bash
# For us-east-1, omit --create-bucket-configuration
aws s3api create-bucket \
  --bucket $LOKI_BUCKET \
  --region $REGION \
  --create-bucket-configuration LocationConstraint=$REGION

aws s3api put-public-access-block \
  --bucket $LOKI_BUCKET \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket $LOKI_BUCKET \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

**Step 2: add the lifecycle rule.** This is the safety net that deletes old objects even if Loki's own retention is misconfigured:

```bash
cat > lifecycle.json <<'EOF'
{
  "Rules": [
    {
      "ID": "expire-loki-objects",
      "Status": "Enabled",
      "Filter": { "Prefix": "" },
      "Expiration": { "Days": 30 },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 7 }
    }
  ]
}
EOF

aws s3api put-bucket-lifecycle-configuration \
  --bucket $LOKI_BUCKET \
  --lifecycle-configuration file://lifecycle.json
```

**Retention rule of thumb:** Loki's own retention (Section 10, `retention_period`, for example 14 days) is the primary mechanism. Set the S3 lifecycle **longer** than the Loki retention (for example 30 days vs 14 days). If S3 expires objects before Loki does, queries can hit missing chunks.

### 4.3 Create the IRSA role for the Loki service account

**Why:** Loki pods need read/write access to the bucket. The role is scoped to this one bucket and this one service account.

**Step 1: create the IAM policy:**

```bash
cat > loki-s3-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ListBucket",
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::${LOKI_BUCKET}"
    },
    {
      "Sid": "ObjectAccess",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::${LOKI_BUCKET}/*"
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name LokiS3Access \
  --policy-document file://loki-s3-policy.json
```

**Step 2: create the role bound to the Loki service account.**

The Loki Helm chart's service account is named `loki` by default. Confirm it for your chart version with `helm template` if you override names.

```bash
eksctl create iamserviceaccount \
  --name loki \
  --namespace monitoring \
  --cluster $CLUSTER \
  --region $REGION \
  --role-name LokiS3Role \
  --role-only \
  --attach-policy-arn arn:aws:iam::${ACCOUNT_ID}:policy/LokiS3Access \
  --approve
```

This creates a role whose trust policy only allows `system:serviceaccount:monitoring:loki` to assume it. If you create the role manually instead, the trust policy looks like this:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/<OIDC_PROVIDER>"
    },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "<OIDC_PROVIDER>:sub": "system:serviceaccount:monitoring:loki",
        "<OIDC_PROVIDER>:aud": "sts.amazonaws.com"
      }
    }
  }]
}
```

(`<OIDC_PROVIDER>` is the issuer URL from step 4.0 without the `https://` prefix.)

**Step 3:** you reference the role in the Loki values file (Section 10) using this annotation:

```yaml
serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::<ACCOUNT_ID>:role/LokiS3Role
```

The same pattern applies to **YACE** (Section 7), with a different policy and service account.

### 4.4 Create the gp3 StorageClass

**Why:** gp3 is cheaper and faster than gp2, and EKS clusters often only have a gp2 default. A StorageClass tells the EBS CSI driver what type of volume to create.

First check what you already have:

```bash
kubectl get storageclass
```

If no `gp3` exists, create it:

```yaml
# storageclass-gp3.yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
provisioner: ebs.csi.aws.com
parameters:
  type: gp3
  encrypted: "true"
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
```

```bash
kubectl apply -f storageclass-gp3.yaml
```

| Setting | Why |
|---|---|
| `WaitForFirstConsumer` | Creates the volume in the same Availability Zone as the pod that uses it |
| `allowVolumeExpansion: true` | Lets you grow Prometheus storage later by editing the PVC size |
| `reclaimPolicy: Delete` | Cleans up volumes when PVCs are deleted. Use `Retain` if you want volumes to survive PVC deletion |
| `encrypted: "true"` | Encrypts volumes with the default EBS KMS key |

> **EKS Auto Mode:** the provisioner is `ebs.csi.eks.amazonaws.com`, not `ebs.csi.aws.com`. Use that value in the StorageClass.

You do **not** create PVs or PVCs by hand. The charts create the PVCs, and the driver provisions the volumes.

---

## 5. Namespace and Metrics Server

```bash
kubectl create namespace monitoring
```

**Metrics Server** is needed for `kubectl top` and HPA. It is **not** part of kube-prometheus-stack.

```bash
# Check if it already exists
kubectl get deployment metrics-server -n kube-system

# If missing, install the EKS add-on
aws eks create-addon --cluster-name $CLUSTER --region $REGION --addon-name metrics-server

# Verify
kubectl top nodes
kubectl top pods -A
```

---

## 6. Install kube-prometheus-stack

### 6.1 Create secrets first

```bash
# Grafana admin credentials
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password='<strong-password>'

# Slack webhook URL (file-based, so it never appears in values files)
kubectl -n monitoring create secret generic alertmanager-slack \
  --from-literal=webhook-url='<slack-webhook-url>'
```

For a production setup, manage these with External Secrets Operator or AWS Secrets Manager instead of creating them by hand.

### 6.2 `kps-values.yaml`

```yaml
prometheus:
  prometheusSpec:
    retention: 15d
    retentionSize: 40GB                 # keep ~10% below the PVC size
    # Pick up ServiceMonitors, PodMonitors, Probes and rules from ALL namespaces
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    probeSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    resources:
      requests: { cpu: 300m, memory: 1Gi }
      limits:   { memory: 2Gi }
    storageSpec:
      volumeClaimTemplate:
        spec:
          storageClassName: gp3
          accessModes: ["ReadWriteOnce"]
          resources:
            requests:
              storage: 50Gi

alertmanager:
  alertmanagerSpec:
    secrets: ["alertmanager-slack"]     # mounted at /etc/alertmanager/secrets/alertmanager-slack/
    storage:
      volumeClaimTemplate:
        spec:
          storageClassName: gp3
          accessModes: ["ReadWriteOnce"]
          resources:
            requests:
              storage: 5Gi
  config:
    route:
      receiver: slack-default
      group_by: ["alertname", "namespace"]
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 4h
      routes:
        - receiver: "null"
          matchers: ['alertname="Watchdog"']
    receivers:
      - name: "null"
      - name: slack-default
        slack_configs:
          - api_url_file: /etc/alertmanager/secrets/alertmanager-slack/webhook-url
            channel: "#<alerts-channel>"
            send_resolved: true

grafana:
  admin:
    existingSecret: grafana-admin
    userKey: admin-user
    passwordKey: admin-password
  persistence:
    enabled: true
    storageClassName: gp3
    size: 10Gi
  # Loki data source (Loki is installed in Section 10)
  additionalDataSources:
    - name: Loki
      type: loki
      access: proxy
      url: http://loki-gateway.monitoring.svc.cluster.local

# Not exposed on EKS, so disable to avoid permanent "target down" alerts
kubeEtcd:
  enabled: false
kubeControllerManager:
  enabled: false
kubeScheduler:
  enabled: false
```

### 6.3 Install

```bash
helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  -n monitoring -f kps-values.yaml
```

Pin a chart version with `--version` once you have a working setup, so upgrades are deliberate.

### 6.4 Check

```bash
kubectl -n monitoring get pods
kubectl -n monitoring get pvc                  # all should be Bound
kubectl -n monitoring port-forward svc/kps-grafana 3000:80
```

Open `http://localhost:3000`. The built-in Kubernetes dashboards should show data.

> The chart's `ingress` options do not apply to Gateway API. Grafana is exposed with an `HTTPRoute` (Section 13).

---

## 7. ALB metrics with YACE (CloudWatch to Prometheus)

With the LBC, the ALB is managed by AWS and has no pods to scrape, so its metrics come from CloudWatch.

### 7.1 IAM policy and role

```bash
cat > yace-policy.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:ListMetrics",
      "tag:GetResources"
    ],
    "Resource": "*"
  }]
}
EOF

aws iam create-policy --policy-name YaceCloudWatchRead --policy-document file://yace-policy.json

# The service account name must match what the chart creates; verify with `helm template`
eksctl create iamserviceaccount \
  --name yace \
  --namespace monitoring \
  --cluster $CLUSTER --region $REGION \
  --role-name YaceRole \
  --role-only \
  --attach-policy-arn arn:aws:iam::${ACCOUNT_ID}:policy/YaceCloudWatchRead \
  --approve
```

### 7.2 Install YACE

`yace-values.yaml` (verify key names against the chart version, especially where the exporter config goes):

```yaml
serviceAccount:
  name: yace
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::<ACCOUNT_ID>:role/YaceRole
serviceMonitor:
  enabled: true
config: |-
  apiVersion: v1alpha1
  discovery:
    jobs:
      - type: AWS/ApplicationELB
        regions: [<aws-region>]
        period: 60
        length: 300
        metrics:
          - { name: RequestCount,              statistics: [Sum] }
          - { name: TargetResponseTime,        statistics: [Average, p95] }
          - { name: HTTPCode_Target_2XX_Count, statistics: [Sum] }
          - { name: HTTPCode_Target_4XX_Count, statistics: [Sum] }
          - { name: HTTPCode_Target_5XX_Count, statistics: [Sum] }
          - { name: HTTPCode_ELB_5XX_Count,    statistics: [Sum] }
          - { name: HealthyHostCount,          statistics: [Average] }
          - { name: UnHealthyHostCount,        statistics: [Average] }
          - { name: ActiveConnectionCount,     statistics: [Sum] }
```

```bash
helm upgrade --install yace prometheus-community/yet-another-cloudwatch-exporter \
  -n monitoring -f yace-values.yaml
```

### 7.3 Notes

- **Cost:** CloudWatch `GetMetricData` is billed per metric requested. Keep the metric list short. At this scale it is typically a few dollars per month.
- **Delay:** CloudWatch data lags 1-3 minutes. Do not set alert windows tighter than that.
- **Per-service visibility:** ALB metrics carry `LoadBalancer` and `TargetGroup` dimensions. If frontend and API route to different Services, they get different target groups, so you can separate them.
- **Limit:** the ALB gives metrics per target group, **not per URL route**. Per-route detail comes from app metrics (Section 12).
- **Alternative:** add Grafana's CloudWatch data source instead of YACE. It is simpler, but you cannot alert on those metrics through Alertmanager as easily.

### 7.4 Scrape the LBC controller itself

Enable the ServiceMonitor in the LBC Helm chart values (verify the exact key in the chart's `values.yaml`), then upgrade LBC. This shows reconcile errors and queue depth, so you notice if Gateway or route reconciliation breaks.

### 7.5 (Optional) ALB access logs

ALB access logs go to S3, not through Alloy. Create a bucket with the ELB log-delivery policy for your region and a 14-30 day lifecycle rule, then enable the `access_logs.s3.*` load balancer attributes through the `LoadBalancerConfiguration` resource attached to your Gateway (check the LBC Gateway API docs for your version). Query them with Athena only when investigating.

---

## 8. Database metrics

### Option A: MySQL on RDS

- Enable **Performance Insights** and **Enhanced Monitoring** on the instance.
- Add RDS to YACE (extra job `type: AWS/RDS` with metrics such as `CPUUtilization`, `DatabaseConnections`, `FreeStorageSpace`, `FreeableMemory`, `ReplicaLag`), or add the CloudWatch data source in Grafana.
- Optionally run the Prometheus MySQL exporter against the RDS endpoint (as below) for MySQL-internal metrics.

### Option B: MySQL in the cluster (and optional on RDS)

Create a limited-privilege monitoring user:

```sql
CREATE USER 'exporter'@'%' IDENTIFIED BY '<password>' WITH MAX_USER_CONNECTIONS 3;
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%';
```

Store the password in a Secret, then install the exporter (verify value names in the chart):

```bash
kubectl -n monitoring create secret generic mysql-exporter-password \
  --from-literal=password='<password>'

helm upgrade --install mysql-exporter prometheus-community/prometheus-mysql-exporter \
  -n monitoring -f mysql-exporter-values.yaml
```

```yaml
# mysql-exporter-values.yaml
mysql:
  host: <mysql-host-or-rds-endpoint>
  port: 3306
  user: exporter
  existingPasswordSecret:
    name: mysql-exporter-password
    key: password
serviceMonitor:
  enabled: true
```

Ensure the DB security group allows traffic from the cluster nodes/pods on port 3306.

---

## 9. Uptime probes (blackbox exporter)

```bash
helm upgrade --install blackbox prometheus-community/prometheus-blackbox-exporter -n monitoring
```

```yaml
# probe.yaml
apiVersion: monitoring.coreos.com/v1
kind: Probe
metadata:
  name: shop-site
  namespace: monitoring
spec:
  jobName: blackbox
  interval: 60s
  module: http_2xx
  prober:
    url: blackbox-prometheus-blackbox-exporter.monitoring.svc:9115
  targets:
    staticConfig:
      static:
        - https://<shop-domain>
        - https://<shop-domain>/<api-health-path>
```

```bash
kubectl apply -f probe.yaml
```

This gives uptime, response time and TLS certificate expiry from the user's point of view. If the exporter Service name differs, check `kubectl -n monitoring get svc`.

---

## 10. Logs: Loki backed by S3

`loki-values.yaml` (trimmed for a single-binary deployment; verify against your chart version, because the Loki chart's schema requirements and key names change between major versions):

```yaml
deploymentMode: SingleBinary          # fine for test-scale; move to SimpleScalable later

loki:
  auth_enabled: false
  commonConfig:
    replication_factor: 1
  schemaConfig:
    configs:
      - from: "2024-04-01"
        store: tsdb
        object_store: s3
        schema: v13
        index:
          prefix: loki_index_
          period: 24h
  storage:
    type: s3
    bucketNames:
      chunks: <loki-bucket>
      ruler: <loki-bucket>
      admin: <loki-bucket>
    s3:
      region: <aws-region>
  limits_config:
    retention_period: 336h            # 14 days (keep S3 lifecycle longer, e.g. 30d)
  compactor:
    retention_enabled: true
    delete_request_store: s3

singleBinary:
  replicas: 1
  persistence:
    storageClass: gp3
    size: 10Gi                        # small working volume (WAL, compactor)

# Scale the distributed-mode components to zero in single-binary mode
read:    { replicas: 0 }
write:   { replicas: 0 }
backend: { replicas: 0 }

# Keep the footprint small
chunksCache:  { enabled: false }
resultsCache: { enabled: false }
lokiCanary:   { enabled: false }
test:         { enabled: false }

serviceAccount:
  create: true
  name: loki
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::<ACCOUNT_ID>:role/LokiS3Role
```

```bash
helm upgrade --install loki grafana/loki -n monitoring -f loki-values.yaml
kubectl -n monitoring get pods -l app.kubernetes.io/name=loki
```

If Loki cannot write to S3, check `kubectl -n monitoring logs <loki-pod>` and confirm the pod has the `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE` environment variables, which indicates the IRSA annotation took effect.

---

## 11. Logs: Alloy (collector)

Alloy runs as a DaemonSet, tails container logs, labels them and ships them to Loki. Note that Promtail is deprecated in favor of Alloy, so do not start new setups on it.

`alloy-values.yaml`:

```yaml
controller:
  type: daemonset

alloy:
  extraEnv:
    - name: NODE_NAME
      valueFrom:
        fieldRef:
          fieldPath: spec.nodeName
  configMap:
    create: true
    content: |
      discovery.kubernetes "pods" {
        role = "pod"
        selectors {
          role  = "pod"
          field = "spec.nodeName=" + sys.env("NODE_NAME")
        }
      }

      discovery.relabel "pods" {
        targets = discovery.kubernetes.pods.targets
        rule {
          source_labels = ["__meta_kubernetes_namespace"]
          target_label  = "namespace"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_name"]
          target_label  = "pod"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_container_name"]
          target_label  = "container"
        }
        rule {
          source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"]
          target_label  = "app"
        }
      }

      loki.source.kubernetes "pods" {
        targets    = discovery.relabel.pods.output
        forward_to = [loki.process.filter.receiver]
      }

      loki.process "filter" {
        // Dropping noise before ingestion is the biggest log-cost saver
        stage.drop {
          expression = ".*(GET /health|GET /healthz|GET /ready).*"
        }
        forward_to = [loki.write.default.receiver]
      }

      loki.write "default" {
        endpoint {
          url = "http://loki-gateway.monitoring.svc.cluster.local/loki/api/v1/push"
        }
      }
```

```bash
helm upgrade --install alloy grafana/alloy -n monitoring -f alloy-values.yaml
```

**Check:** in Grafana → Explore → Loki, run `{namespace="<your-app-namespace>"}`.

**Label rules:** keep Loki labels **low cardinality** (`namespace`, `app`, `pod`, `container`, `level`). Never use user IDs, order IDs or trace IDs as labels. Search for them in the log body instead (`|= "order-123"`).

**About log format:** you get whatever the apps print to stdout. Plain text is searchable (`{app="api"} |= "error"`). If the Go app logs JSON, you can filter by field with `| json`. Never log secrets, card data or personal data.

---

## 12. App-level metrics (per-route RED metrics)

The ALB only shows metrics per target group. To see `/checkout` versus `/products`, instrument the Go API once.

**Code (about 4 lines):**

```go
import "github.com/ansrivas/fiberprometheus/v2"

prom := fiberprometheus.New("shop-api")
prom.RegisterAt(app, "/metrics")
app.Use(prom.Middleware)
```

This exposes request count, latency histograms, status codes and in-flight requests per route, plus Go runtime metrics (goroutines, GC, heap).

**ServiceMonitor in your app's Helm chart** (the `api.*` helper names are placeholders for your chart's helpers; the Service port must be named `http`):

```yaml
{{- if .Values.metrics.enabled }}
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: {{ include "api.fullname" . }}
spec:
  selector:
    matchLabels:
      {{- include "api.selectorLabels" . | nindent 6 }}
  endpoints:
    - port: http
      path: /metrics
      interval: 30s
{{- end }}
```

Prometheus scrapes the Service inside the cluster. **Do not** create an `HTTPRoute` for `/metrics`, so it never becomes public.

Later, add business metrics with `prometheus/client_golang`: `orders_created_total`, `payment_failures_total`, `cart_abandoned_total`.

**If you cannot change code yet:** skip this section. ALB metrics cover traffic, errors and latency per target group in the meantime. An eBPF agent such as Grafana Beyla (or the OpenTelemetry eBPF instrumentation it is moving toward) can produce per-route metrics with no code change, at the cost of privileged DaemonSet access and less clean route names. Check current docs before choosing it.

---

## 13. Alerts and Grafana access

### 13.1 Alert rules (keep them in Git)

kube-prometheus-stack already ships alerts for CrashLoopBackOff, OOMKilled, node pressure, PVC filling up and more. Add your own as a `PrometheusRule`. **Confirm exact metric and label names in Grafana Explore before relying on these expressions**, because they depend on the exporter versions.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: shop-alerts
  namespace: monitoring
spec:
  groups:
    - name: alb
      rules:
        - alert: AlbHighTarget5xxRate
          expr: |
            sum(aws_applicationelb_httpcode_target_5xx_count_sum)
              / sum(aws_applicationelb_request_count_sum) > 0.02
          for: 5m
          labels: { severity: critical }
          annotations:
            summary: "ALB target 5xx rate above 2%"
            runbook_url: "<runbook-url>"
        - alert: AlbUnhealthyTargets
          expr: max by (dimension_TargetGroup) (aws_applicationelb_un_healthy_host_count_average) > 0
          for: 5m
          labels: { severity: warning }
        - alert: AlbElb5xx
          expr: sum(aws_applicationelb_httpcode_elb_5xx_count_sum) > 0
          for: 5m
          labels: { severity: critical }
    - name: availability
      rules:
        - alert: SiteDown
          expr: probe_success{job="blackbox"} == 0
          for: 2m
          labels: { severity: critical }
          annotations:
            summary: "{{ $labels.instance }} is down"
    - name: api
      rules:
        # Enable after Section 12 (labels depend on the fiberprometheus version)
        - alert: ApiHighErrorRate
          expr: |
            sum(rate(http_requests_total{service="shop-api",status_code=~"5.."}[5m]))
              / sum(rate(http_requests_total{service="shop-api"}[5m])) > 0.02
          for: 5m
          labels: { severity: critical }
```

Also consider: RDS high connections, high CPU and low free storage, LBC reconcile errors, and Loki or Prometheus ingestion errors. Route `critical` to a pager or Slack, and `warning` to a quieter channel. Test routing by firing a test alert.

### 13.2 Expose Grafana through the LBC Gateway

Before adding a route, decide:

1. **Internal vs internet-facing.** Grafana should normally be on an **internal** Gateway (or behind SSO). Because the scheme is set in `LoadBalancerConfiguration`, a separate internal Gateway for tools is cleaner than sharing the public shop Gateway. Each extra Gateway means another ALB (roughly $16-25 per month plus usage).
2. **Route attachment.** The Gateway listener's `allowedRoutes` must permit routes from the `monitoring` namespace.
3. **Health check.** Grafana's health endpoint is `/api/health`. Configure it through a `TargetGroupConfiguration` so the target is not marked unhealthy.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: grafana
  namespace: monitoring
spec:
  parentRefs:
    - name: <tools-gateway>
      namespace: <gateway-namespace>
  hostnames: ["grafana.<your-domain>"]
  rules:
    - backendRefs:
        - name: kps-grafana
          port: 80
```

To avoid a second ALB during the test phase, use `kubectl port-forward` or a VPN. **Never expose Prometheus or Alertmanager publicly.**

LBC's Gateway API support is newer than its Ingress support. Check the LBC docs for your version's feature status, feature gates and CRDs (`LoadBalancerConfiguration`, `TargetGroupConfiguration`).

---

## 14. Dashboards

- Import community dashboards: **Node Exporter Full**, **MySQL Overview**, **Go runtime/processes**, and an AWS ALB dashboard (built on the YACE metrics).
- Build a **Shop Overview** dashboard: requests per second, error rate, p95 latency, pod restarts, DB connections, and uptime.
- Store dashboard JSON in Git as ConfigMaps labeled `grafana_dashboard: "1"`, so the Grafana sidecar loads them automatically.

---

## 15. Deferred items

| Item | When | How |
|---|---|---|
| Traces | When you can change code | OpenTelemetry SDK (`otelfiber`, `otelsql`) → OTel Collector → Tempo (S3), with Grafana links between metrics, traces and logs |
| Structured JSON logs with `trace_id` | With tracing | `zerolog`, `zap` or `slog` |
| Business metrics | After `fiberprometheus` | `prometheus/client_golang` |
| HA and long-term metrics | Real production load | 2 Prometheus replicas, Thanos or Amazon Managed Prometheus via remote_write, Loki SimpleScalable, PodDisruptionBudgets |
| SSO for Grafana | Before sharing access widely | Grafana OIDC settings in `kps-values.yaml` |

---

## 16. Verification checklist

**AWS and storage**
- [ ] `aws-ebs-csi-driver` add-on is `ACTIVE`
- [ ] `kubectl get storageclass` shows `gp3`
- [ ] `kubectl -n monitoring get pvc` shows all PVCs `Bound`
- [ ] Loki bucket is receiving objects, with the lifecycle rule applied (`aws s3api get-bucket-lifecycle-configuration --bucket $LOKI_BUCKET`)

**Metrics**
- [ ] `kubectl top nodes` works
- [ ] Prometheus → Status → Targets: everything is **UP** (kubelet, node-exporter, kube-state-metrics, YACE, blackbox, MySQL exporter, API)
- [ ] ALB metrics (`aws_applicationelb_*`) appear in Grafana Explore
- [ ] A test alert reaches Slack or email

**Logs**
- [ ] `{namespace="<app-namespace>"}` returns logs in Grafana Explore
- [ ] Health-check lines are filtered out

**Access**
- [ ] Grafana is reachable through the route (or port-forward) with authentication
- [ ] Prometheus and Alertmanager are not publicly exposed

---

## 17. Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| PVC stuck in `Pending` | EBS CSI driver missing, wrong StorageClass name, or missing IAM permissions | `kubectl describe pvc`, `kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-ebs-csi-driver` |
| Pod cannot reschedule after node loss | EBS volume is in a different AZ than any available node | Run nodes in every AZ |
| Loki `AccessDenied` or no objects in S3 | IRSA annotation missing, service account name mismatch, or wrong trust policy | Pod env has `AWS_ROLE_ARN`; trust policy `sub` matches `system:serviceaccount:monitoring:loki` |
| YACE returns no metrics | Missing IAM permissions, wrong region, or no matching ALB tags/dimensions | YACE pod logs; `aws cloudwatch list-metrics --namespace AWS/ApplicationELB` |
| ServiceMonitor not scraped | Selector labels or port name mismatch, or selector-nil flags not set | Prometheus → Status → Service Discovery |
| "Target down" alerts for etcd, scheduler, controller-manager | Control plane components are not exposed on EKS | Keep them disabled in `kps-values.yaml` |
| No logs in Loki | Alloy cannot reach Loki, or relabel/RBAC problem | `kubectl -n monitoring logs ds/alloy` |

---

## 18. Cost notes

- Expect roughly **1.5-3 GB RAM and about 1 vCPU** for the whole stack at modest volume, so usually one extra `t3.large` or `m5.large` node.
- Realistic infrastructure cost is **about $30-80 per month** for a modest cluster (extra node or part of one, EBS, a few dollars of S3, CloudWatch API calls).
- Biggest levers: filter logs in Alloy, keep Prometheus retention at 15 days, limit metric cardinality (watch `prometheus_tsdb_head_series`), keep the YACE metric list short, use S3 lifecycle rules, and use Spot nodes or scale down when the test cluster is idle.
- A dedicated tools Gateway adds an ALB (roughly $16-25 per month). Use port-forward or a VPN in the test phase if you want to avoid that.
