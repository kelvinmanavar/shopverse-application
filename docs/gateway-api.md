# Gateway API setup on EKS (AWS Load Balancer Controller + ACM + Route 53)

This guide sets up public HTTPS traffic for ShopVerse on **each** EKS cluster. Run every step once for dev and once for prod.

```
Browser ──HTTPS──> ALB (internet-facing, ACM certificate)        <- created by AWS Load Balancer Controller
                    │   :80  -> 301 redirect to HTTPS               from the Gateway "public-gateway"
                    │   :443 -> rules from the HTTPRoute "shopverse"
                    ├── /api/*, /health  -> backend pods  (pod IPs, port 8080)
                    └── /*               -> frontend pods (pod IPs, port 8080)
```

| What | Where it's defined | Who applies it |
|---|---|---|
| Gateway API CRDs, AWS Load Balancer Controller | This guide, steps 2–4 | You, once per cluster |
| GatewayClass, Gateway, ALB settings, HTTP→HTTPS redirect | [`k8s/gateway/gateway.yaml`](../k8s/gateway/gateway.yaml) | You, once per cluster (step 6) |
| App routing (`HTTPRoute` "shopverse") | [`helm/shopverse/templates/httproute.yaml`](../helm/shopverse/templates/httproute.yaml) | The CD pipeline, on every deploy |

Versions used: AWS Load Balancer Controller **v3.7.0** (Helm chart 3.7.0), Gateway API CRDs **v1.6.0** (the version the controller is built for).

---

## Prerequisites

- `aws` CLI v2, `kubectl`, `helm` (v3 or v4), and `envsubst` (from the `gettext` package)
- Cluster-admin access to both clusters
- A Route 53 **public hosted zone** for `kmanavar.online`. If the domain is registered somewhere else (GoDaddy, etc.), set the registrar's name servers to the hosted zone's 4 NS records.
- **EKS Pod Identity Agent** add-on on each cluster (step 3 uses it):
  ```bash
  aws eks describe-addon --cluster-name "$CLUSTER" --addon-name eks-pod-identity-agent --query addon.status
  # If missing:
  aws eks create-addon --cluster-name "$CLUSTER" --addon-name eks-pod-identity-agent
  ```

---

## Step 0: Set variables for the environment

Run this block first in your terminal. All later commands use these variables.

**Dev:**
```bash
export AWS_REGION=us-east-1                 # your region
export CLUSTER=<dev-cluster-name>
export APP_HOST=dev.kmanavar.online
export ENV=dev
```

**Prod** (open a new terminal, or re-export):
```bash
export AWS_REGION=us-east-1
export CLUSTER=<prod-cluster-name>
export APP_HOST=kmanavar.online
export ENV=prod
```

Shared values (same for both):
```bash
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export VPC_ID=$(aws eks describe-cluster --name "$CLUSTER" --region "$AWS_REGION" \
  --query cluster.resourcesVpcConfig.vpcId --output text)
ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name kmanavar.online \
  --query 'HostedZones[0].Id' --output text)
export ZONE_ID=${ZONE_ID##*/}               # strip "/hostedzone/"

aws eks update-kubeconfig --name "$CLUSTER" --region "$AWS_REGION"
echo "$ENV  cluster=$CLUSTER  vpc=$VPC_ID  zone=$ZONE_ID  host=$APP_HOST"
```

---

## Step 1: Tag the public subnets

The controller places the internet-facing ALB in subnets tagged `kubernetes.io/role/elb=1`. It needs at least two, in different Availability Zones.

```bash
aws ec2 describe-subnets --region "$AWS_REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:kubernetes.io/role/elb,Values=1" \
  --query 'Subnets[].[SubnetId,AvailabilityZone]' --output table
```

If the list is empty, tag the public subnets. This belongs in the infra repo's VPC Terraform; the CLI fix is:

```bash
aws ec2 create-tags --resources <public-subnet-1> <public-subnet-2> \
  --tags Key=kubernetes.io/role/elb,Value=1
```

---

## Step 2: Install the Gateway API CRDs

Install these **before** the controller. The controller turns on its Gateway API support only when it finds these CRDs at startup.

```bash
# Standard Gateway API resources (GatewayClass, Gateway, HTTPRoute, ...)
kubectl apply --server-side=true \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml

# AWS-specific resources (LoadBalancerConfiguration, TargetGroupConfiguration, ListenerRuleConfiguration)
kubectl apply --server-side=true \
  -f https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.7.0/config/crd/gateway/gateway-crds.yaml
```

Check:
```bash
kubectl get crd gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io \
  loadbalancerconfigurations.gateway.k8s.aws targetgroupconfigurations.gateway.k8s.aws
```

---

## Step 3: IAM role for the controller

**3a. IAM policy** (once per AWS account; dev and prod share it):

```bash
curl -fsSL -o lbc-iam-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.7.0/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://lbc-iam-policy.json
```

If the policy already exists from an older controller install, update it to this version, because newer versions need extra permissions:
```bash
aws iam create-policy-version \
  --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/AWSLoadBalancerControllerIAMPolicy" \
  --policy-document file://lbc-iam-policy.json --set-as-default
```

**3b. Role per cluster** (uses EKS Pod Identity):

```bash
cat > lbc-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "pods.eks.amazonaws.com" },
    "Action": ["sts:AssumeRole", "sts:TagSession"]
  }]
}
EOF

aws iam create-role \
  --role-name "aws-load-balancer-controller-${ENV}" \
  --assume-role-policy-document file://lbc-trust.json

aws iam attach-role-policy \
  --role-name "aws-load-balancer-controller-${ENV}" \
  --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/AWSLoadBalancerControllerIAMPolicy"

aws eks create-pod-identity-association \
  --cluster-name "$CLUSTER" \
  --namespace kube-system \
  --service-account aws-load-balancer-controller \
  --role-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:role/aws-load-balancer-controller-${ENV}"
```

---

## Step 4: Install the AWS Load Balancer Controller

First check whether the infra repo already installed it:

```bash
kubectl -n kube-system get deploy aws-load-balancer-controller \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

- **Not found:** install it with the command below.
- **Found, older than v2.14:** upgrade it with the same command. ALB Gateway support needs v2.14 or later.
- **Found, v2.14 or later:** skip the install, but restart it so it detects the CRDs from step 2:
  `kubectl -n kube-system rollout restart deployment aws-load-balancer-controller`

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo update eks

helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --version 3.7.0 \
  --set clusterName="$CLUSTER" \
  --set region="$AWS_REGION" \
  --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --wait
```

Check:
```bash
kubectl -n kube-system get deploy aws-load-balancer-controller          # READY 2/2
kubectl -n kube-system logs deploy/aws-load-balancer-controller | grep -i gateway | head
```

---

## Step 5: TLS certificate in ACM

The certificate must be in the **same region** as the cluster. Each environment gets its own certificate.

```bash
export ACM_CERT_ARN=$(aws acm request-certificate \
  --region "$AWS_REGION" \
  --domain-name "$APP_HOST" \
  --validation-method DNS \
  --query CertificateArn --output text)
echo "$ACM_CERT_ARN"

sleep 15   # ACM needs a moment to generate the validation record

read -r VAL_NAME VAL_VALUE < <(aws acm describe-certificate --region "$AWS_REGION" \
  --certificate-arn "$ACM_CERT_ARN" \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord.[Name,Value]' --output text)

aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$VAL_NAME\", \"Type\": \"CNAME\", \"TTL\": 300,
    \"ResourceRecords\": [{ \"Value\": \"$VAL_VALUE\" }] } }] }"

aws acm wait certificate-validated --region "$AWS_REGION" --certificate-arn "$ACM_CERT_ARN"
echo "Certificate issued"
```

Keep the `ACM_CERT_ARN` value. Step 6 needs it, and you need it again if you re-apply the Gateway later.

---

## Step 6: Create the Gateway

[`k8s/gateway/gateway.yaml`](../k8s/gateway/gateway.yaml) contains:

| Resource | Purpose |
|---|---|
| Namespace `gateway-system` | Home for the shared Gateway |
| GatewayClass `aws-alb` | Hands Gateways of this class to the AWS Load Balancer Controller (`gateway.k8s.aws/alb`) |
| TargetGroupConfiguration `default-ip-targets` | Sends traffic to pod IPs (so the app's ClusterIP Services work), health check `/health` |
| LoadBalancerConfiguration `public-alb` | Internet-facing ALB, ACM certificate and TLS 1.2/1.3 policy on port 443 |
| Gateway `public-gateway` | Listener `http` (80) and `https` (443). Only namespaces labelled `shopverse.io/gateway-access: "true"` can attach to `https`. |
| HTTPRoute `http-to-https-redirect` | Port 80 answers every request with a 301 to HTTPS |

Apply it with the certificate from step 5:

```bash
envsubst '$ACM_CERT_ARN' < k8s/gateway/gateway.yaml | kubectl apply -f -
```

Wait for the ALB (2–4 minutes):

```bash
kubectl get gatewayclass aws-alb                          # ACCEPTED: True
kubectl -n gateway-system get gateway public-gateway -w   # wait for PROGRAMMED: True and an ADDRESS
```

The `ADDRESS` is the ALB's DNS name. The HTTPS listener is added after the app's HTTPRoute attaches in step 9, so `https://` won't answer before the first deploy.

---

## Step 7: DNS record for the hostname

Point the hostname at the ALB with a Route 53 **alias** record. An alias is required for the apex `kmanavar.online`, because DNS doesn't allow a CNAME there.

```bash
ALB_DNS=$(kubectl -n gateway-system get gateway public-gateway \
  -o jsonpath='{.status.addresses[0].value}')
ALB_ZONE_ID=$(aws elbv2 describe-load-balancers --region "$AWS_REGION" \
  --query "LoadBalancers[?DNSName=='${ALB_DNS}'].CanonicalHostedZoneId" --output text)
echo "$ALB_DNS  $ALB_ZONE_ID"

aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$APP_HOST\", \"Type\": \"A\",
    \"AliasTarget\": { \"HostedZoneId\": \"$ALB_ZONE_ID\", \"DNSName\": \"$ALB_DNS\",
                       \"EvaluateTargetHealth\": false } } }] }"
```

Check (can take a minute):
```bash
dig +short "$APP_HOST"
curl -sI "http://$APP_HOST/" | head -3        # HTTP/1.1 301, Location: https://...
```

If the Gateway is ever deleted and recreated, the ALB gets a new DNS name, so re-run this step.

---

## Step 8: Namespace label and GitHub variables

The `shopverse` namespace needs the label that the `https` listener allows. [`k8s/bootstrap/deployer-rbac.yaml`](../k8s/bootstrap/deployer-rbac.yaml) already sets it. If you haven't applied it yet ([docs/cicd.md](cicd.md) step 4):

```bash
kubectl apply -f k8s/bootstrap/deployer-rbac.yaml
kubectl get ns shopverse --show-labels | grep gateway-access
```

Then set these **Environment variables** in GitHub (Settings > Environments > `dev` / `prod`):

| Variable | Value |
|---|---|
| `GATEWAY_NAME` | `public-gateway` |
| `GATEWAY_NAMESPACE` | `gateway-system` |
| `GATEWAY_SECTION` | `https` |

`GATEWAY_SECTION=https` matters. Without it, the app route also tries to attach to the port-80 listener, which only accepts the redirect route.

---

## Step 9: Deploy and verify

Run the CD workflow (push to `main`, or **Actions > CD > Run workflow**). After the dev job, or after approving prod:

```bash
# Route accepted by the Gateway? Look for Accepted=True and ResolvedRefs=True under status.parents
kubectl -n shopverse get httproute shopverse \
  -o jsonpath='{range .status.parents[*]}{.parentRef.sectionName}: {range .conditions[*]}{.type}={.status} {end}{"\n"}{end}'

curl -sI "http://$APP_HOST/" | head -1                 # 301
curl -s  "https://$APP_HOST/health"; echo               # {"status":"healthy"}
curl -s -o /dev/null -w "%{http_code}\n" "https://$APP_HOST/"              # 200
curl -s -o /dev/null -w "%{http_code}\n" "https://$APP_HOST/api/products"  # 200
```

Check target health in AWS (all targets should be `healthy`):
```bash
ALB_ARN=$(aws elbv2 describe-load-balancers --region "$AWS_REGION" \
  --query "LoadBalancers[?DNSName=='${ALB_DNS}'].LoadBalancerArn" --output text)
for tg in $(aws elbv2 describe-target-groups --load-balancer-arn "$ALB_ARN" \
              --query 'TargetGroups[].TargetGroupArn' --output text); do
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output text
done
```

Repeat steps 0–9 with the prod variables.

---

## Troubleshooting

| Symptom | Likely cause | Check / fix |
|---|---|---|
| GatewayClass `ACCEPTED` stays `Unknown` | Controller started before the CRDs existed, or is older than v2.14 | Restart it: `kubectl -n kube-system rollout restart deploy aws-load-balancer-controller` |
| Gateway never gets an `ADDRESS` | Untagged subnets, missing IAM permissions, or a bad certificate ARN | `kubectl -n gateway-system describe gateway public-gateway` and the controller logs |
| Controller logs `AccessDenied` | Pod Identity association missing or policy out of date | `aws eks list-pod-identity-associations --cluster-name "$CLUSTER"`; redo step 3 |
| HTTPRoute shows `NotAllowedByListeners` | Namespace label missing, or route attached to `http` | Step 8: label and `GATEWAY_SECTION=https` |
| HTTPRoute shows `ResolvedRefs=False` | Service name or port in the route doesn't exist | `kubectl -n shopverse get svc` |
| Browser gets `503` | No healthy targets | Target health (step 9). Pods must answer `/health` on their container port. |
| Browser gets `500` on a path | ALB couldn't find the backend Service for that rule | Same as `ResolvedRefs=False` |
| Certificate error in browser | Wrong certificate on the listener, or DNS points at the other environment's ALB | `ACM_CERT_ARN` used in step 6; `dig +short $APP_HOST` |
| Smoke test in CD fails right after the first deploy | DNS not created yet, or the HTTPS listener is still being added | Steps 7 and 9; re-run the workflow |

Controller logs:
```bash
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100
```

---

## Removing it

Delete the Gateway **before** deleting a cluster. The controller then deletes the ALB, its target groups, and its security groups. If the cluster goes first, those AWS resources are left behind and keep costing money.

```bash
kubectl delete -f k8s/gateway/gateway.yaml     # wait until the ALB is gone in the EC2 console
```

---

## Moving this into the infra repo later

Steps 1–4 (subnet tags, CRDs, IAM, controller) and 5–7 (certificate, Gateway, DNS) are one-time platform setup that fits Terraform well: `aws_iam_policy`, `aws_eks_pod_identity_association`, `helm_release`, `aws_acm_certificate` with `aws_acm_certificate_validation`, `aws_route53_record`, and `kubernetes_manifest` for `gateway.yaml`. The app repo only needs the three GitHub variables from step 8.

Sources: [AWS Load Balancer Controller Gateway API guide](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/gateway/gateway/), [L7 (ALB) Gateway guide](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/gateway/l7gateway/), [customization (LoadBalancerConfiguration, TargetGroupConfiguration)](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/gateway/customization/).
