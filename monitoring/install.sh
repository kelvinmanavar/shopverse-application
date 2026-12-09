#!/usr/bin/env bash
# Install the monitoring stack on ONE cluster (run once for dev, once for prod).
# Usage:  ENV=dev CLUSTER=<name> REGION=<region> LOKI_BUCKET=<bucket> \
#         SHOP_DOMAIN=dev.kmanavar.online ALERTS_CHANNEL=<slack-channel> \
#         KPS_VERSION=<x> LOKI_VERSION=<x> ALLOY_VERSION=<x> YACE_VERSION=<x> BLACKBOX_VERSION=<x> \
#         ./monitoring/install.sh [step...]
# Steps (default: all, in order): prereqs secrets kps yace blackbox loki alloy rules verify
# Opt-in step, never run by default: grafana-route (public Grafana, dev only)
# Pin chart versions: `helm search repo <chart> --versions | head`. Loki chart: grafana-community/loki (NOT grafana/loki).
# Prerequisite not done here: an IRSA role shopverse-<env>-monitoring-secrets for ServiceAccount monitoring/monitoring-secrets that can read
# the two Secrets Manager secrets named in external-secrets.yaml. External Secrets Operator must be installed.
set -euo pipefail

: "${ENV:?}" "${CLUSTER:?}" "${REGION:?}" "${LOKI_BUCKET:?}" "${SHOP_DOMAIN:?}" "${ALERTS_CHANNEL:?}"
: "${KPS_VERSION:?}" "${LOKI_VERSION:?}" "${ALLOY_VERSION:?}" "${YACE_VERSION:?}" "${BLACKBOX_VERSION:?}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
NS=monitoring
# IAM role for the Loki service account. Override if your role has another name (e.g. LokiS3Role).
LOKI_ROLE=${LOKI_ROLE:-shopverse-${ENV}-loki-s3}

# Fill placeholders into a temp copy so the repo files stay generic.
render() {
  sed -e "s|<region>|$REGION|g" -e "s|<aws-region>|$REGION|g" -e "s|<env>|$ENV|g" \
      -e "s|<ACCOUNT_ID>|$ACCOUNT_ID|g" -e "s|<loki-role>|$LOKI_ROLE|g" -e "s|<loki-bucket>|$LOKI_BUCKET|g" \
      -e "s|<shop-domain>|$SHOP_DOMAIN|g" -e "s|<alerts-channel>|$ALERTS_CHANNEL|g" "$HERE/$1" > "$WORK/$1"
  echo "$WORK/$1"
}

prereqs() {
  echo "== prereqs"
  kubectl config current-context
  read -r -p "Cluster above is the $ENV cluster? [y/N] " a; [[ $a == y ]] || exit 1
  eksctl utils associate-iam-oidc-provider --cluster "$CLUSTER" --region "$REGION" --approve
  aws eks describe-addon --cluster-name "$CLUSTER" --region "$REGION" --addon-name aws-ebs-csi-driver \
    --query addon.status --output text || { echo "Install the EBS CSI add-on first (monitoring.md 4.1)"; exit 1; }
  kubectl get storageclass gp3 >/dev/null 2>&1 || kubectl apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: { name: gp3 }
provisioner: ebs.csi.aws.com
parameters: { type: gp3, encrypted: "true" }
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
EOF
  kubectl get deployment metrics-server -n kube-system >/dev/null 2>&1 || \
    aws eks create-addon --cluster-name "$CLUSTER" --region "$REGION" --addon-name metrics-server
  kubectl get ns $NS >/dev/null 2>&1 || kubectl create namespace $NS
  aws s3api head-bucket --bucket "$LOKI_BUCKET" 2>/dev/null || \
    echo "WARNING: bucket $LOKI_BUCKET missing. Create it, plus shopverse-<env>-loki-s3, shopverse-<env>-yace (monitoring.md 4.2, 4.3, 7.1)."
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null
  # OSS Loki chart moved here (grafana/loki 7.x is the Enterprise Logs chart).
  helm repo add grafana-community https://grafana-community.github.io/helm-charts >/dev/null
  helm repo update >/dev/null
}

secrets() {
  echo "== secrets (External Secrets)"
  kubectl -n $NS create serviceaccount monitoring-secrets --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n $NS annotate serviceaccount monitoring-secrets --overwrite \
    "eks.amazonaws.com/role-arn=arn:aws:iam::${ACCOUNT_ID}:role/shopverse-${ENV}-monitoring-secrets"
  kubectl apply -f "$(render external-secrets.yaml)"
  kubectl -n $NS wait --for=condition=Ready externalsecret/grafana-admin externalsecret/alertmanager-slack --timeout=120s
}

kps() {
  echo "== kube-prometheus-stack"
  local extra=()
  [[ $ENV == dev ]] && extra=(-f "$(render kps-values-dev.yaml)")
  helm upgrade --install kps prometheus-community/kube-prometheus-stack -n $NS --version "$KPS_VERSION" \
    -f "$(render kps-values.yaml)" "${extra[@]}" --wait --timeout 10m
}

yace()     { echo "== yace";     helm upgrade --install yace prometheus-community/yet-another-cloudwatch-exporter -n $NS --version "$YACE_VERSION" -f "$(render yace-values.yaml)" --wait; }
blackbox() { echo "== blackbox"; helm upgrade --install blackbox prometheus-community/prometheus-blackbox-exporter -n $NS --version "$BLACKBOX_VERSION" --wait
             kubectl apply -f "$(render probe.yaml)"; }
loki()     { echo "== loki";     helm upgrade --install loki grafana-community/loki -n $NS --version "$LOKI_VERSION" -f "$(render loki-values.yaml)" --wait --timeout 10m; }
alloy()    { echo "== alloy";    helm upgrade --install alloy grafana/alloy -n $NS --version "$ALLOY_VERSION" -f "$(render alloy-values.yaml)" --wait; }
rules()    { echo "== alert rules"; kubectl apply -f "$HERE/alert-rules.yaml"; }
# Opt-in (not in the default steps): public Grafana at https://grafana.$SHOP_DOMAIN. See MANUAL-STEPS.md G8.
grafana-route() {
  echo "== grafana route"
  kubectl label namespace $NS shopverse.io/gateway-access=true --overwrite
  kubectl apply -f "$(render grafana-route.yaml)"
  kubectl -n $NS get httproute grafana
}

verify() {
  echo "== verify"
  kubectl -n $NS get pods
  kubectl -n $NS get pvc
  kubectl top nodes || true
  echo "Next: port-forward Prometheus (svc/kps-kube-prometheus-stack-prometheus 9090) and check Status > Targets."
  echo "Then deploy the app with metrics.enabled=true and check the shopverse-backend target."
}

steps=("$@"); [[ ${#steps[@]} -gt 0 ]] || steps=(prereqs secrets kps yace blackbox loki alloy rules verify)
for s in "${steps[@]}"; do "$s"; done
