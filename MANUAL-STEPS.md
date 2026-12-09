# Manual steps performed on the bastion and the EKS cluster (dev)

This file lists every step that was done by hand, outside the GitHub pipelines and outside the infra repo's Terraform. It is built from the Kiro chat sessions for this project (17 Nov to 7 Dec). Only the dev environment was set up. Nothing in the chats shows prod being touched.

## How to read this

| Tag | Meaning |
|---|---|
| **[CONFIRMED]** | You pasted the output, or said you ran it. |
| **[SUGGESTED]** | The chat gave the command, but nothing shows whether you ran it or what happened. Check before you rely on it. |

Where a command appears in more than one chat, the corrected version is used (IRSA instead of Pod Identity, `ap-south-1`, kubectl 1.35).

## Environment

| Item | Value |
|---|---|
| AWS account | `756808989997` |
| Region | `ap-south-1` |
| EKS cluster | `app-dev-eks`, Kubernetes 1.35, API endpoint private only, access entries (no `aws-auth`) |
| Nodes | `app-dev-ng`, managed group, `t3.small`, min 2, max 3 |
| Bastion | Amazon Linux (`ec2-user@ip-10-0-0-204`), reached through SSM only, instance role `app-dev-bastion-role` |
| Runner EC2 | Ubuntu (`ip-10-0-0-79`), user `runner`, runner name `shopverse-dev` |
| RDS | MySQL, database `appdb`, master secret `rds!db-fc5664af-...` (managed by RDS) |
| Domain | `kmanavar.online` bought at Hostinger, DNS hosted in Route 53 |

Variables used by most commands below:

```bash
export AWS_REGION=ap-south-1 REGION=ap-south-1
export CLUSTER=app-dev-eks ENV=dev
export AWS_ACCOUNT_ID=XXXXXXXX ACCOUNT_ID=XXXXXXXX
export APP_HOST=dev.kmanavar.online
```

---

## Part A. Bastion host

### A1. Install tools [CONFIRMED]
Source: `install-commands`. The first version pinned kubectl v1.30, which is outside the supported range for a 1.35 cluster. Use 1.34 to 1.36.

```bash
sudo dnf install -y curl unzip jq git gettext      # gettext provides envsubst

# AWS CLI v2 (skip if `aws --version` already works)
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip awscliv2.zip && sudo ./aws/install && aws --version

# kubectl, within one minor version of the cluster (1.35)
K8S_VER=v1.35.11
curl -LO "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl"
curl -LO "https://dl.k8s.io/release/${K8S_VER}/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check
sudo install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl
kubectl version --client

# Helm
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
helm version

# eksctl (used later for IAM roles for service accounts)
curl -sL "https://github.com/eksctl-io/eksctl/releases/latest/download/eksctl_Linux_amd64.tar.gz" | tar xz -C /tmp
sudo mv /tmp/eksctl /usr/local/bin && eksctl version
```

### A2. Let the bastion role call `eks:DescribeCluster` [CONFIRMED]
`aws eks update-kubeconfig` failed with `AccessDeniedException` because `app-dev-bastion-role` had no EKS policy. Run this from an identity that can edit IAM.

```bash
cat > eks-describe-policy.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["eks:DescribeCluster"],
    "Resource": "arn:aws:eks:ap-south-1:756808989997:cluster/app-dev-eks"
  }]
}
EOF
aws iam put-role-policy --role-name app-dev-bastion-role \
  --policy-name eks-describe-cluster --policy-document file://eks-describe-policy.json
```

Terraform does not manage this inline policy. Add it to the infra repo or the next apply may remove it.

### A3. Give the bastion role access inside the cluster [SUGGESTED]
The chat gave these commands for the "Unauthorized" error that follows A2. Later `kubectl` output from the bastion shows it had cluster access, so some form of this was done.

```bash
aws eks create-access-entry --cluster-name app-dev-eks --region ap-south-1 \
  --principal-arn arn:aws:iam::756808989997:role/app-dev-bastion-role

aws eks associate-access-policy --cluster-name app-dev-eks --region ap-south-1 \
  --principal-arn arn:aws:iam::756808989997:role/app-dev-bastion-role \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster
```

### A4. Connect and verify [CONFIRMED]

```bash
aws eks update-kubeconfig --name app-dev-eks --region ap-south-1
kubectl get nodes          # expect 2 Ready nodes
```

---

## Part B. Platform add-ons installed on the cluster (from the bastion)

Follows `docs/gateway-api.md` steps 0 to 8, which you said you applied. Changes versus the document: the controller uses IRSA created by the infra repo (not Pod Identity), and the region is `ap-south-1`.

### B1. Variables and kubeconfig [CONFIRMED]

```bash
export VPC_ID=$(aws eks describe-cluster --name $CLUSTER --region $AWS_REGION \
  --query cluster.resourcesVpcConfig.vpcId --output text)
ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name kmanavar.online \
  --query 'HostedZones[0].Id' --output text)
export ZONE_ID=${ZONE_ID##*/}
echo "ZONE_ID=[$ZONE_ID]"      # must not be empty or None
```

### B2. Check the public subnet tags [CONFIRMED, step 1 of the guide]
The ALB needs two public subnets tagged `kubernetes.io/role/elb=1`.

```bash
aws ec2 describe-subnets --region $AWS_REGION \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:kubernetes.io/role/elb,Values=1" \
  --query 'Subnets[].[SubnetId,AvailabilityZone]' --output table
# Only if the list is empty (also add the tags in the infra repo):
aws ec2 create-tags --resources <public-subnet-1> <public-subnet-2> \
  --tags Key=kubernetes.io/role/elb,Value=1
```

### B3. Install the Gateway API CRDs [CONFIRMED, step 2]
Install these before the controller.

```bash
kubectl apply --server-side=true \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml
kubectl apply --server-side=true \
  -f https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.7.0/config/crd/gateway/gateway-crds.yaml

kubectl get crd gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io \
  loadbalancerconfigurations.gateway.k8s.aws targetgroupconfigurations.gateway.k8s.aws
```

### B4. Load Balancer Controller IAM [CONFIRMED, step 3]
The role `app-dev-lb-controller-role` and its policy come from the infra repo (IRSA). The manual part was checking that the policy is current for v3.7.0.

```bash
# In the infra repo
export LBC_ROLE_ARN=$(terraform output -raw lb_controller_role_arn)

curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.7.0/docs/install/iam_policy.json \
  | jq -S . > /tmp/lbc-policy-v3.7.0.json
diff <(jq -S . path/to/lb_controller_iam_policy.json) /tmp/lbc-policy-v3.7.0.json && echo "policy is up to date"
# If it differs: replace the vendored JSON in the infra repo and run terraform apply.
```

### B5. Install the Load Balancer Controller [CONFIRMED, step 4]

```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update eks
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system --version 3.7.0 \
  --set clusterName="$CLUSTER" --set region="$AWS_REGION" --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true --set serviceAccount.name=aws-load-balancer-controller \
  --set serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="$LBC_ROLE_ARN" \
  --wait

kubectl -n kube-system get deploy aws-load-balancer-controller
kubectl -n kube-system logs deploy/aws-load-balancer-controller | grep -i gateway | head
```

If the controller was already running, restart it so it detects the CRDs:
`kubectl -n kube-system rollout restart deployment aws-load-balancer-controller`

### B6. Install External Secrets Operator [CONFIRMED]
The infra repo does not install it. By 3 Dec the ESO logs show it running in the `external-secrets` namespace.

```bash
helm repo add external-secrets https://charts.external-secrets.io && helm repo update
helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets --create-namespace --set installCRDs=true --wait

kubectl get crd secretstores.external-secrets.io externalsecrets.external-secrets.io
kubectl get crd secretstores.external-secrets.io -o jsonpath='{.spec.versions[*].name}{"\n"}'   # must include v1
```

---

## Part C. AWS resources created by hand for the app

### C1. JWT secret [CONFIRMED]
The ESO log shows it fetching `shopverse/dev/jwt-secret`.

```bash
aws secretsmanager create-secret --region ap-south-1 --name shopverse/dev/jwt-secret \
  --secret-string "$(openssl rand -base64 48)"
```

### C2. IAM role for External Secrets (IRSA) [SUGGESTED]
The chart's service account is `shopverse/shopverse-secrets`. The chat proposed the role `app-dev-eso-role` and a `SECRETS_ROLE_ARN` GitHub variable. The chats do not show whether it was created by CLI or by the infra repo. Confirm it exists.

```bash
OIDC=$(aws eks describe-cluster --name app-dev-eks --region ap-south-1 \
  --query cluster.identity.oidc.issuer --output text | sed 's#https://##')
RDS_SECRET_ARN=$(aws rds describe-db-instances --region ap-south-1 \
  --db-instance-identifier <db-id> --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)

cat > trust.json <<EOF
{ "Version": "2012-10-17", "Statement": [{
  "Effect": "Allow",
  "Principal": { "Federated": "arn:aws:iam::756808989997:oidc-provider/${OIDC}" },
  "Action": "sts:AssumeRoleWithWebIdentity",
  "Condition": { "StringEquals": {
    "${OIDC}:sub": "system:serviceaccount:shopverse:shopverse-secrets",
    "${OIDC}:aud": "sts.amazonaws.com" } } }] }
EOF
aws iam create-role --role-name app-dev-eso-role --assume-role-policy-document file://trust.json

cat > perms.json <<EOF
{ "Version": "2012-10-17", "Statement": [{
  "Effect": "Allow",
  "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
  "Resource": ["${RDS_SECRET_ARN}",
    "arn:aws:secretsmanager:ap-south-1:756808989997:secret:shopverse/dev/jwt-secret-*"] }] }
EOF
aws iam put-role-policy --role-name app-dev-eso-role --policy-name read-shopverse-secrets \
  --policy-document file://perms.json
```

### C3. Look up `RDS_SECRET_NAME` [CONFIRMED]
Needed for the GitHub variable. Use single quotes because of the `!`.

```bash
aws rds describe-db-instances --region ap-south-1 --db-instance-identifier <db-id> \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text
aws secretsmanager describe-secret --region ap-south-1 --secret-id '<that ARN>' --query Name --output text
aws secretsmanager list-secrets --region ap-south-1 \
  --query "SecretList[?starts_with(Name,'rds!')].Name" --output text
```

### C4. Check the database name [SUGGESTED]
The database is `appdb` (set in `helm/shopverse/values-dev.yaml`). The backend does not create the database. Check from a MySQL client pod in the cluster: `SHOW DATABASES;`.

### C5. RDS security group [SUGGESTED]
The RDS security group must allow TCP 3306 from `app-dev-eks-node-sg`.

---

## Part D. DNS, certificate, Gateway and namespace

### D1. Point Hostinger at Route 53 [CONFIRMED]
Done outside AWS. Copy the 4 NS records of the `kmanavar.online` hosted zone into Hostinger's nameserver settings, then check:

```bash
dig NS kmanavar.online +short
```

### D2. Request and validate the ACM certificate [CONFIRMED, step 5]
You hit `MalformedInput ... expected UpdateHostedZoneCommentRequest`. The cause is an empty `$ZONE_ID`, `$VAL_NAME` or `$VAL_VALUE`. Check them before the Route 53 call.

```bash
export ACM_CERT_ARN=$(aws acm request-certificate --region $AWS_REGION \
  --domain-name "$APP_HOST" --validation-method DNS --query CertificateArn --output text)
sleep 15
read -r VAL_NAME VAL_VALUE < <(aws acm describe-certificate --region $AWS_REGION \
  --certificate-arn "$ACM_CERT_ARN" \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord.[Name,Value]' --output text)
echo "ZONE_ID=[$ZONE_ID] VAL_NAME=[$VAL_NAME] VAL_VALUE=[$VAL_VALUE]"

aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$VAL_NAME\", \"Type\": \"CNAME\", \"TTL\": 300,
    \"ResourceRecords\": [{ \"Value\": \"$VAL_VALUE\" }] } }] }"
aws acm wait certificate-validated --region $AWS_REGION --certificate-arn "$ACM_CERT_ARN"
```

### D3. Create the Gateway [CONFIRMED, step 6]

```bash
envsubst '$ACM_CERT_ARN' < k8s/gateway/gateway.yaml | kubectl apply -f -
kubectl get gatewayclass aws-alb                          # ACCEPTED: True
kubectl -n gateway-system get gateway public-gateway -w   # wait for PROGRAMMED: True and an ADDRESS
```

### D4. Route 53 alias record for the app host [CONFIRMED, step 7]

```bash
ALB_DNS=$(kubectl -n gateway-system get gateway public-gateway -o jsonpath='{.status.addresses[0].value}')
ALB_ZONE_ID=$(aws elbv2 describe-load-balancers --region $AWS_REGION \
  --query "LoadBalancers[?DNSName=='${ALB_DNS}'].CanonicalHostedZoneId" --output text)
aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$APP_HOST\", \"Type\": \"A\",
    \"AliasTarget\": { \"HostedZoneId\": \"$ALB_ZONE_ID\", \"DNSName\": \"$ALB_DNS\",
                       \"EvaluateTargetHealth\": false } } }] }"
dig +short "$APP_HOST"
curl -sI "http://$APP_HOST/" | head -3      # 301 to HTTPS
```

### D5. Namespace and deployer RBAC [CONFIRMED, step 8]
Re-apply this file whenever it changes. G7 added a rule for ServiceMonitors.

```bash
kubectl apply -f k8s/bootstrap/deployer-rbac.yaml
kubectl get ns shopverse --show-labels | grep gateway-access
```

### D6. EKS access entry for the GitHub deploy role [CONFIRMED]
You said the entry for `app-dev-github-deploy-role` already exists.

```bash
aws eks create-access-entry --cluster-name app-dev-eks --region ap-south-1 \
  --principal-arn arn:aws:iam::756808989997:role/app-dev-github-deploy-role \
  --kubernetes-groups shopverse-deployers --type STANDARD
aws eks list-associated-access-policies --cluster-name app-dev-eks \
  --principal-arn arn:aws:iam::756808989997:role/app-dev-github-deploy-role
```

### D7. GitHub settings (browser, not bastion) [CONFIRMED]
In Settings > Environments > `dev`, set `AWS_ROLE_ARN`, `EKS_CLUSTER_NAME`, `DB_HOST`, `RDS_SECRET_NAME`, `SECRETS_ROLE_ARN`, `GATEWAY_NAME=public-gateway`, `GATEWAY_NAMESPACE=gateway-system`, `GATEWAY_SECTION=https`. Set the repository variable `AWS_REGION=ap-south-1`.

---

## Part E. Self-hosted GitHub runner (separate EC2 in the cluster VPC) [CONFIRMED]

The EKS endpoint is private, so the deploy job runs on this instance (`runs-on: [self-hosted, linux, "shopverse-${{ inputs.environment }}"]`).

### E1. Prepare the instance

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y curl jq git unzip docker.io
sudo adduser --disabled-password --gecos "" runner
sudo usermod -aG docker runner
```

Network: allow TCP 443 from the runner's security group to the EKS cluster security group.

### E2. Register the runner (as user `runner`)
Take the exact download commands and token from GitHub: Settings > Actions > Runners > New self-hosted runner.

```bash
sudo su - runner
mkdir actions-runner && cd actions-runner
# download and tar xzf as shown by GitHub
./config.sh --url https://github.com/<owner>/<repo> --token <TOKEN>
#   runner group: press Enter (Default)
#   runner name:  shopverse-dev
#   extra labels: shopverse-dev
#   work folder:  press Enter (_work)
./run.sh        # test only; stop it with Ctrl+C
```

### E3. Run it as a service (as `ubuntu`, because `runner` has no sudo)
`/home/runner` is private to `runner`, so use `sudo bash -c`.

```bash
exit
sudo bash -c 'cd /home/runner/actions-runner && ./svc.sh install runner && ./svc.sh start && ./svc.sh status'
```

### E4. Verify

```bash
curl -sk https://<cluster-endpoint>/healthz        # returned "ok"
docker --version; aws --version; git --version
sudo -u runner docker ps
```

`aws sts get-caller-identity` returns `NoCredentials` on this instance. That is expected. The workflow gets credentials through GitHub OIDC.

---

## Part F. Debug commands used after the first failed deploy [CONFIRMED]

The first CD run failed at the Helm step and Helm rolled the release back. These commands were used to investigate.

```bash
kubectl get pods -A | grep -i external-secrets
kubectl -n external-secrets logs deploy/external-secrets --tail=200 | grep -iE "shopverse|error|denied|assume"
kubectl -n shopverse get pods,externalsecret,secretstore
kubectl -n shopverse describe secretstore shopverse-aws-secrets-manager
kubectl -n shopverse logs deploy/shopverse-backend --previous
```

The pipeline's kubectl version was also changed from v1.37.2 to v1.35.11 in `deploy-env.yaml`. That is a code change, not a manual step.

---

## Part G. Monitoring stack and autoscaler (from the bastion, 5 Dec)

Files are in `monitoring/`. They were moved to the bastion with git, because SSM does not support `scp`.
kubectl -n shopverse get servicemonitor shopverse-backend
### G1. Checks on the existing cluster [CONFIRMED]

```bash
kubectl get sc                                                    # only gp2 at the start
kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-ebs-csi-driver
aws eks describe-addon --cluster-name $CLUSTER --region $REGION --addon-name aws-ebs-csi-driver \
  --query "addon.{status:status,role:serviceAccountRoleArn}" --output table
```
The EBS CSI driver was already installed by the infra repo (role `app-dev-ebs-csi-role`).

### G2. S3 bucket for Loki [CONFIRMED]
You created `shopverse-loki-logs` yourself. The hardening commands were suggested, so check the bucket.

```bash
aws s3api put-public-access-block --bucket shopverse-loki-logs --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket shopverse-loki-logs --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-bucket-lifecycle-configuration --bucket shopverse-loki-logs --lifecycle-configuration \
  '{"Rules":[{"ID":"expire-loki-objects","Status":"Enabled","Filter":{"Prefix":""},"Expiration":{"Days":30},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}]}'
```

### G3. IAM roles for service accounts through eksctl [CONFIRMED]
Three CloudFormation stacks exist (all `CREATE_COMPLETE`):
`eksctl-app-dev-eks-addon-iamserviceaccount-monitoring-loki` (role `LokiS3Role`), `...-monitoring-yace` (role `shopverse-dev-yace`), `...-monitoring-monitoring-secrets` (role `shopverse-dev-monitoring-secrets`).

```bash
export LOKI_BUCKET=shopverse-loki-logs

# Loki
aws iam create-policy --policy-name shopverse-$ENV-loki-s3 --policy-document "{
 \"Version\":\"2012-10-17\",\"Statement\":[
  {\"Effect\":\"Allow\",\"Action\":[\"s3:ListBucket\"],\"Resource\":\"arn:aws:s3:::$LOKI_BUCKET\"},
  {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:DeleteObject\"],\"Resource\":\"arn:aws:s3:::$LOKI_BUCKET/*\"}]}"
eksctl create iamserviceaccount --name loki --namespace monitoring \
  --cluster $CLUSTER --region $REGION --role-name shopverse-$ENV-loki-s3 --role-only \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/shopverse-$ENV-loki-s3 --approve

# YACE (read-only CloudWatch)
aws iam create-policy --policy-name shopverse-$ENV-yace --policy-document '{
 "Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":
 ["cloudwatch:GetMetricData","cloudwatch:GetMetricStatistics","cloudwatch:ListMetrics","tag:GetResources"],"Resource":"*"}]}'
eksctl create iamserviceaccount --name yace --namespace monitoring \
  --cluster $CLUSTER --region $REGION --role-name shopverse-$ENV-yace --role-only \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/shopverse-$ENV-yace --approve

# External Secrets reader for the monitoring namespace
aws iam create-policy --policy-name shopverse-$ENV-monitoring-secrets --policy-document "{
 \"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",
 \"Action\":[\"secretsmanager:GetSecretValue\",\"secretsmanager:DescribeSecret\"],
 \"Resource\":[\"arn:aws:secretsmanager:$REGION:$ACCOUNT_ID:secret:shopverse/$ENV/grafana-admin-*\",
               \"arn:aws:secretsmanager:$REGION:$ACCOUNT_ID:secret:shopverse/$ENV/alertmanager-slack-*\"]}]}"
kubectl get ns monitoring >/dev/null 2>&1 || kubectl create namespace monitoring
eksctl create iamserviceaccount --name monitoring-secrets --namespace monitoring \
  --cluster $CLUSTER --region $REGION --role-name shopverse-$ENV-monitoring-secrets --role-only \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/shopverse-$ENV-monitoring-secrets --approve
```

The Loki stack ended up with the role name `LokiS3Role`, not `shopverse-dev-loki-s3`. `install.sh` was changed to accept `LOKI_ROLE`.

### G4. Secrets Manager secrets [CONFIRMED]
Both secrets synced into the cluster (`grafana-admin`, `alertmanager-slack`), so both exist.

```bash
read -r -s -p "Grafana admin password: " GP; echo
aws secretsmanager create-secret --region $REGION --name shopverse/$ENV/grafana-admin \
  --secret-string "$(jq -n --arg p "$GP" '{username:"admin",password:$p}')"; unset GP

read -r -s -p "Slack webhook URL: " SW; echo
aws secretsmanager create-secret --region $REGION --name shopverse/$ENV/alertmanager-slack \
  --secret-string "$(jq -n --arg w "$SW" '{"webhook-url":$w}')"; unset SW
```

### G5. Chart versions and install script [CONFIRMED]

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add grafana-community https://grafana-community.github.io/helm-charts
helm repo update
helm search repo prometheus-community/kube-prometheus-stack
helm search repo grafana-community/loki

export ENV=dev CLUSTER=app-dev-eks REGION=ap-south-1
export LOKI_BUCKET=shopverse-loki-logs LOKI_ROLE=LokiS3Role
export SHOP_DOMAIN=dev.kmanavar.online ALERTS_CHANNEL=alerts
export KPS_VERSION=94.5.0 LOKI_VERSION=21.6.6 ALLOY_VERSION=1.16.0 YACE_VERSION=0.39.1 BLACKBOX_VERSION=12.0.0

cd monitoring
./install.sh prereqs secrets        # OK: OIDC provider associated, SecretStore and both ExternalSecrets created
kubectl -n monitoring get externalsecret
./install.sh kps yace blackbox loki alloy rules verify   # kps timed out, see G6
```

### G6. Install failure and the autoscaler [CONFIRMED]
`kps` timed out because the nodes hit the pod limit (`0/2 nodes are available: 2 Too many pods`, `t3.small` allows 11 pods). Cluster Autoscaler was installed to add a node.

```bash
kubectl -n monitoring get pods
kubectl -n monitoring get pvc
kubectl get nodes -o custom-columns=NAME:.metadata.name,TYPE:.metadata.labels.node\\.kubernetes\\.io/instance-type,MAXPODS:.status.allocatable.pods

# IAM for the autoscaler
aws iam create-policy --policy-name shopverse-dev-cluster-autoscaler --policy-document '{
 "Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":["autoscaling:DescribeAutoScalingGroups","autoscaling:DescribeAutoScalingInstances",
   "autoscaling:DescribeLaunchConfigurations","autoscaling:DescribeScalingActivities","autoscaling:DescribeTags",
   "ec2:DescribeImages","ec2:DescribeInstanceTypes","ec2:DescribeLaunchTemplateVersions","ec2:GetInstanceTypesFromInstanceRequirements","eks:DescribeNodegroup"],"Resource":"*"},
  {"Effect":"Allow","Action":["autoscaling:SetDesiredCapacity","autoscaling:TerminateInstanceInAutoScalingGroup"],"Resource":"*",
   "Condition":{"StringEquals":{"aws:ResourceTag/k8s.io/cluster-autoscaler/enabled":"true"}}}]}'
eksctl create iamserviceaccount --name cluster-autoscaler --namespace kube-system \
  --cluster $CLUSTER --region $REGION --role-name shopverse-dev-cluster-autoscaler --role-only \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/shopverse-dev-cluster-autoscaler --approve

# Autoscaler chart (version matches Kubernetes 1.35)
helm repo add autoscaler https://kubernetes.github.io/autoscaler && helm repo update
helm upgrade --install cluster-autoscaler autoscaler/cluster-autoscaler -n kube-system --version 9.59.0 \
  --set autoDiscovery.clusterName=$CLUSTER --set awsRegion=$REGION \
  --set rbac.serviceAccount.name=cluster-autoscaler \
  --set rbac.serviceAccount.annotations."eks\.amazonaws\.com/role-arn"=arn:aws:iam::$ACCOUNT_ID:role/shopverse-dev-cluster-autoscaler \
  --set extraArgs.balance-similar-node-groups=true \
  --set extraArgs.skip-nodes-with-system-pods=false \
  --wait

kubectl -n kube-system logs deploy/cluster-autoscaler-aws-cluster-autoscaler --tail=30
```

Optional steps from the same chat, with no evidence you ran them: raising the node group max size (`aws eks update-nodegroup-config ... maxSize=4`), tagging the Auto Scaling group, and requesting a vCPU quota increase (`aws service-quotas request-service-quota-increase --service-code ec2 --quota-code L-1216C47A --region ap-south-1 --desired-value 16`).

Outcome: the autoscaler asked for a third node and AWS refused it with `VcpuLimitExceeded` (account limit of 8 vCPUs). The two `kps` PVCs (Prometheus, Alertmanager) did bind. The chats do not show that `yace`, `blackbox`, `loki`, `alloy` and `rules` finished installing.

### G7. Scrape the backend with a ServiceMonitor (8 Dec)
Do this after `kube-prometheus-stack` is running, because the chart's ServiceMonitor needs the `monitoring.coreos.com` CRDs.

**1. Check Prometheus and the site probe [CONFIRMED].** All 12 jobs were `up`, and both blackbox probes returned `1`.

```bash
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090:9090 >/dev/null 2>&1 &
sleep 2
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.health)\t\(.labels.job)\t\(.lastError)"' | sort | uniq -c
curl -s 'localhost:9090/api/v1/query?query=probe_success' | jq -r '.data.result[] | "\(.value[1])\t\(.metric.instance)"'
kill $!
```

**2. Turn on the ServiceMonitor [CONFIRMED].** Add a top-level key at the end of `helm/shopverse/values-dev.yaml`. It must not be indented under another key.

```yaml
metrics:
  enabled: true
```

The first deploy after this failed with `cannot get resource "servicemonitors" in API group "monitoring.coreos.com"`. The `shopverse-deployer` Role did not allow ServiceMonitors.

**3. Allow the deploy role to manage ServiceMonitors [SUGGESTED].** `k8s/bootstrap/deployer-rbac.yaml` now has this rule in the `shopverse-deployer` Role, after the `external-secrets.io` rule:

```yaml
  - apiGroups: [monitoring.coreos.com]
    resources: [servicemonitors]
    verbs: [get, list, watch, create, update, patch, delete]
```

The deploy role cannot change its own RBAC, so apply it from the bastion. Pull first, so you apply the updated file:

```bash
git pull origin develop
grep -A3 monitoring.coreos.com k8s/bootstrap/deployer-rbac.yaml     # the rule must be there
kubectl apply -f k8s/bootstrap/deployer-rbac.yaml
kubectl auth can-i create servicemonitors -n shopverse --as=x --as-group=shopverse-deployers   # expect "yes"
```

The first `can-i` check returned `no`, because the bastion still had the old file. Do the same on the prod cluster before you set `metrics.enabled: true` in `values-prod.yaml`.

**4. Redeploy and check the target [SUGGESTED].** Re-run **Actions > CD > Run workflow**, then:

```bash
kubectl -n shopverse get servicemonitor shopverse-backend
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090:9090 >/dev/null 2>&1 &
sleep 2
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | select(.labels.job | test("shopverse")) | "\(.health)\t\(.scrapeUrl)\t\(.lastError)"'
kill $!
```

Expect one `up` target that scrapes `/metrics` on the backend Service. Prometheus picks up the ServiceMonitor without extra labels, because `kps-values.yaml` sets `serviceMonitorSelectorNilUsesHelmValues: false`. The chart's NetworkPolicy already allows scrapes from the `monitoring` namespace.

### G8. Public Grafana at `https://grafana.dev.kmanavar.online` (dev only) [SUGGESTED]
Grafana shows both metrics (Prometheus data source) and logs (Loki data source). It reuses the app's Gateway and ALB. The login page is public, which is accepted for dev. Do not run this on prod.

Repo files: `monitoring/grafana-route.yaml` (HTTPRoute and a Grafana health check on `/api/health`), the `grafana-route` step in `install.sh`, and `root_url` in `kps-values-dev.yaml`.

**1. Certificate that covers the new hostname.** The D2 certificate covers only `dev.kmanavar.online`. Request one that also covers `*.dev.kmanavar.online`. Both names use the same validation record, so you create one CNAME.

```bash
export ACM_CERT_ARN=$(aws acm request-certificate --region $AWS_REGION \
  --domain-name "$APP_HOST" --subject-alternative-names "*.$APP_HOST" \
  --validation-method DNS --query CertificateArn --output text)
sleep 15
read -r VAL_NAME VAL_VALUE < <(aws acm describe-certificate --region $AWS_REGION \
  --certificate-arn "$ACM_CERT_ARN" \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord.[Name,Value]' --output text)
echo "ZONE_ID=[$ZONE_ID] VAL_NAME=[$VAL_NAME] VAL_VALUE=[$VAL_VALUE]"
aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$VAL_NAME\", \"Type\": \"CNAME\", \"TTL\": 300,
    \"ResourceRecords\": [{ \"Value\": \"$VAL_VALUE\" }] } }] }"
aws acm wait certificate-validated --region $AWS_REGION --certificate-arn "$ACM_CERT_ARN"
```

If the validation record already exists from D2, the UPSERT leaves it unchanged.

**2. Point the Gateway at the new certificate.** The app keeps working, because the new certificate also covers `dev.kmanavar.online`.

```bash
envsubst '$ACM_CERT_ARN' < k8s/gateway/gateway.yaml | kubectl apply -f -
aws elbv2 describe-listeners --region $AWS_REGION --load-balancer-arn $(aws elbv2 describe-load-balancers \
  --region $AWS_REGION --query "LoadBalancers[?DNSName=='$(kubectl -n gateway-system get gateway public-gateway \
  -o jsonpath='{.status.addresses[0].value}')'].LoadBalancerArn" --output text) \
  --query "Listeners[?Port==\`443\`].Certificates[].CertificateArn" --output text    # should print the new ARN
```

Delete the old D2 certificate only after the listener shows the new ARN.

**3. Re-run kube-prometheus-stack (for `root_url`) and add the route.** Use the G5 variables, including `SHOP_DOMAIN=dev.kmanavar.online`.

```bash
git pull origin develop
cd monitoring
kubectl -n monitoring get svc kps-grafana     # the route expects this name and port 80
./install.sh kps grafana-route
kubectl -n monitoring get httproute grafana -o jsonpath='{.status.parents[0].conditions[*].type}={.status.parents[0].conditions[*].status}'; echo
```

The route conditions should show `Accepted` and `ResolvedRefs` as `True`.

**4. DNS record for the new hostname.** Same as D4, with another name.

```bash
ALB_DNS=$(kubectl -n gateway-system get gateway public-gateway -o jsonpath='{.status.addresses[0].value}')
ALB_ZONE_ID=$(aws elbv2 describe-load-balancers --region $AWS_REGION \
  --query "LoadBalancers[?DNSName=='${ALB_DNS}'].CanonicalHostedZoneId" --output text)
aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"grafana.$APP_HOST\", \"Type\": \"A\",
    \"AliasTarget\": { \"HostedZoneId\": \"$ALB_ZONE_ID\", \"DNSName\": \"$ALB_DNS\",
                       \"EvaluateTargetHealth\": false } } }] }"
```

**5. Check.**

```bash
dig +short grafana.dev.kmanavar.online
curl -s https://grafana.dev.kmanavar.online/api/health     # {"database":"ok",...}
```

Open `https://grafana.dev.kmanavar.online` and log in as `admin` with the password from `shopverse/dev/grafana-admin`. Metrics: **Dashboards**, or **Explore > Prometheus**. Logs: **Explore > Loki**, for example `{namespace="shopverse"}`.

If you get a `502` or `503`, check the target group health in the EC2 console (Load Balancers > the ALB > the `monitoring/kps-grafana` target group). Unhealthy targets mean the health check or the security group rule for pod port 3000 is wrong.

To remove public access: `kubectl delete -f` the rendered `grafana-route.yaml` and delete the `grafana` Route 53 record.

---

## Part H. Clean-up before destroying the cluster (in progress when the chats end)

You asked which hand-made resources must be removed before the infra repo's destroy workflow runs. Do these in order, on the bastion, with the dev context.

```bash
kubectl config current-context        # must be the dev cluster

# 1. App routing and monitoring (so AWS resources are deleted properly)
kubectl delete httproute --all -A
kubectl -n gateway-system delete gateway public-gateway
aws elbv2 describe-load-balancers --region ap-south-1 --query "LoadBalancers[].LoadBalancerName"   # wait until empty
helm -n monitoring uninstall kps loki alloy yace blackbox
helm -n kube-system uninstall cluster-autoscaler
kubectl -n monitoring delete pvc --all
kubectl delete ns monitoring
kubectl get pv
aws ec2 describe-volumes --region ap-south-1 --filters Name=status,Values=available \
  --query "Volumes[].[VolumeId,Size,Tags]" --output text

# 2. eksctl CloudFormation stacks (termination protection is on, and you hit this error [CONFIRMED])
STACK=eksctl-app-dev-eks-addon-iamserviceaccount-kube-system-cluster-autoscaler
aws cloudformation update-termination-protection --region ap-south-1 --stack-name $STACK --no-enable-termination-protection
aws cloudformation delete-stack --region ap-south-1 --stack-name $STACK
aws cloudformation wait stack-delete-complete --region ap-south-1 --stack-name $STACK
# Repeat for ...-monitoring-loki, ...-monitoring-yace, ...-monitoring-monitoring-secrets.
# Only delete stacks with "addon-iamserviceaccount" in the name.

# 3. IAM policies and secrets created by hand
aws iam list-policies --scope Local \
  --query "Policies[?contains(PolicyName,'shopverse') || contains(PolicyName,'Loki') || contains(PolicyName,'autoscaler')].[PolicyName,Arn]" --output text
aws iam delete-policy --policy-arn <arn>          # one per policy
aws secretsmanager delete-secret --region ap-south-1 --secret-id shopverse/dev/grafana-admin
aws secretsmanager delete-secret --region ap-south-1 --secret-id shopverse/dev/alertmanager-slack
aws secretsmanager delete-secret --region ap-south-1 --secret-id shopverse/dev/jwt-secret

# 4. Loki bucket (it is not in Terraform)
aws s3 rm s3://shopverse-loki-logs --recursive
aws s3api delete-bucket --bucket shopverse-loki-logs --region ap-south-1

# 5. Run the infra repo destroy workflow, then look for leftovers
aws elbv2 describe-load-balancers --region ap-south-1 --query "LoadBalancers[].LoadBalancerName"
aws ec2 describe-volumes --region ap-south-1 --query "Volumes[?State=='available'].VolumeId"
aws ec2 describe-network-interfaces --region ap-south-1 --filters Name=status,Values=available \
  --query "NetworkInterfaces[].[NetworkInterfaceId,Description]" --output text
aws ec2 describe-security-groups --region ap-south-1 \
  --query "SecurityGroups[?starts_with(GroupName,'k8s-')].[GroupId,GroupName]" --output text
aws logs describe-log-groups --region ap-south-1 --log-group-name-prefix /aws/eks
aws route53 list-resource-record-sets --hosted-zone-id <zone-id> --query "ResourceRecordSets[?contains(Name,'kmanavar')]"
```

Also remove by hand (not covered above): the ACM certificate validation record and the `dev.kmanavar.online` alias record in Route 53, the ACM certificate, and the `app-dev-eso-role` role if the infra repo does not own it. Do not delete `/aws/eks/app-dev-eks/cluster` before the destroy. It has 30-day retention, so the infra repo most likely owns it.

---

## Part I. Not manual (owned by the infra repo or the pipelines)

These came up in the chats but are not hand steps on the cluster or the bastion.

- EKS cluster, node group, VPC, RDS, KMS key, EBS CSI add-on, OIDC provider, `app-dev-lb-controller-role`, `app-dev-bastion-role`, `app-dev-github-deploy-role`, ECR repositories (infra repo).
- RDS master password rotation. It defaults to 7 days. To change it to 90 days, set `aws_secretsmanager_secret_rotation` with `automatically_after_days = 90` in the infra repo. A CLI change (`aws secretsmanager rotate-secret ... --rotation-rules '{"ScheduleExpression":"rate(90 days)"}' --no-rotate-immediately`) can be overwritten by the next apply. After a rotation, restart the backend (`kubectl -n shopverse rollout restart deploy/shopverse-backend`) or install Stakater Reloader.
- App deployment (`helm upgrade --install`), image push to ECR and the smoke test (`cd.yaml`, `deploy-env.yaml`).

## Gaps to check

- The chats never show the final state of the `yace`, `blackbox`, `loki`, `alloy` and `rules` installs. Run `helm -n monitoring list -a` to see.
- C2 (`app-dev-eso-role`) and A3 (bastion access entry) have no pasted proof. Verify them with `aws iam get-role --role-name app-dev-eso-role` and `aws eks list-access-entries --cluster-name app-dev-eks`.
- The `docs/gateway-api.md` file still describes Pod Identity for the controller. Your cluster uses IRSA, so steps 3 and 4 in that file differ from what you ran (see B4 and B5).
- Prod: none of these steps were run for the prod cluster.
