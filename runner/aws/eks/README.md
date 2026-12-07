# AWS EKS Deployment for Matillion Runner

This directory contains Terraform configurations for deploying the Matillion Maia Runner using Amazon EKS (Elastic Kubernetes Service) - a managed Kubernetes service that provides enterprise-grade security, reliability, and scalability.

## Overview

AWS EKS deployment provides:
- **Managed Kubernetes Control Plane**: AWS handles the Kubernetes API server and etcd
- **Worker Node Flexibility**: Choose from EC2, Fargate, or hybrid deployments
- **Advanced Scaling**: Horizontal Pod Autoscaler (HPA), Vertical Pod Autoscaler (VPA), and Cluster Autoscaler
- **Comprehensive Monitoring**: Native integration with CloudWatch, plus support for Prometheus/Grafana
- **Sidecar Support**: Deploy metrics exporters and other sidecar containers
- **Kubernetes Ecosystem**: Full access to Kubernetes tools and operators

## Architecture

```
┌───────────────────────────────────────────────────────────────────┐
│                           AWS Account                             │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │                      EKS Cluster                             │ |
│  │  ┌─────────────────────────────────────────────────────────┐ │ │
│  │  │                 Control Plane                           │ │ │
│  │  │           (Managed by AWS)                              │ │ │
│  │  │  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐      │ │ │
│  │  │  │ API Server  │  │    etcd     │  │ Controller  │      │ │ │
│  │  │  │             │  │             │  │   Manager   │      │ │ │
│  │  │  └─────────────┘  └─────────────┘  └─────────────┘      │ │ │
│  │  └─────────────────────────────────────────────────────────┘ │ │
│  │  ┌─────────────────────────────────────────────────────────┐ │ │
│  │  │                  Worker Nodes                           │ │ │
│  │  │  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐      │ │ │
│  │  │  │   Node 1    │  │   Node 2    │  │   Node N    │      │ │ │
│  │  │  │ ┌─────────┐ │  │ ┌─────────┐ │  │ ┌─────────┐ │      │ │ │
│  │  │  │ │ Runner  │ │  │ │ Runner  │ │  │ │ Runner  │ │      │ │ │
│  │  │  │ │   Pod   │ │  │ │   Pod   │ │  │ │   Pod   │ │      │ │ │
│  │  │  │ │ ┌─────┐ │ │  │ │ ┌─────┐ │ │  │ │ ┌─────┐ │ │      │ │ │
│  │  │  │ │ │Run. │ │ │  │ │ │Run. │ │ │  │ │ │Run. │ │ │      │ │ │
│  │  │  │ │ └─────┘ │ │  │ │ └─────┘ │ │  │ │ └─────┘ │ │      │ │ │
│  │  │  │ │ ┌─────┐ │ │  │ │ ┌─────┐ │ │  │ │ ┌─────┐ │ │      │ │ │
│  │  │  │ │ │Metrc│ │ │  │ │ │Metrc│ │ │  │ │ │Metrc│ │ │      │ │ │
│  │  │  │ │ │Exprt│ │ │  │ │ │Exprt│ │ │  │ │ │Exprt│ │ │      │ │ │
│  │  │  │ │ └─────┘ │ │  │ │ └─────┘ │ │  │ │ └─────┘ │ │      │ │ │
│  │  │  │ └─────────┘ │  │ └─────────┘ │  │ └─────────┘ │      │ │ │
│  │  │  └─────────────┘  └─────────────┘  └─────────────┘      │ │ │
│  │  └─────────────────────────────────────────────────────────┘ │ │
│  └──────────────────────────────────────────────────────────────┘ │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │                    Supporting Services                       │ │
│  │  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐           │ │
│  │  │   Secrets   │  │   S3 Data   │  │ CloudWatch  │           │ │
│  │  │  Manager    │  │   Storage   │  │  Monitoring │           │ │
│  │  └─────────────┘  └─────────────┘  └─────────────┘           │ │
│  └──────────────────────────────────────────────────────────────┘ │
└───────────────────────────────────────────────────────────────────┘
```

## Prerequisites

### Required Tools
- [Terraform 1.2+](https://www.terraform.io/downloads.html)
- [AWS CLI](https://aws.amazon.com/cli/) configured with appropriate permissions
- [kubectl](https://kubernetes.io/docs/tasks/tools/) for cluster management
- [Helm 3.0+](https://helm.sh/docs/intro/install/) for application deployment

### AWS Account Requirements
- Valid AWS account with EKS service enabled
- Sufficient EC2 service quotas for worker nodes
- VPC with public/private subnet configuration

### Image Delivery & Network Requirements

The Runner image for this deployment is pulled from `public.ecr.aws/matillion/etl-agent` (via the Helm chart's `values-aws.yaml`). Worker nodes must have network access to that registry — via open egress, a whitelisted egress path, or a private mirror in your deployment region for zero-egress environments. ECR Public's API is hosted only in `us-east-1` / `us-west-2`, so deployments in other regions must reach `us-east-1` over the internet to pull the public image.

See [Network Requirements for Pulling the Runner Image](../../../blogs/runner-image-pull-network-requirements.md) for supported network patterns and configuration steps. For broader EKS networking guidance (NAT Gateway, private subnets, cluster connectivity), see [NETWORKING.md](./NETWORKING.md).

### Required AWS Permissions

```bash
# Configure AWS CLI
aws configure

# Verify permissions
aws sts get-caller-identity
```

Required IAM permissions:
- EKS cluster and node group management
- EC2 instance and Auto Scaling group management
- IAM role creation and management
- VPC and networking resource management
- AWS Secrets Manager access
- S3 bucket operations
- CloudWatch logs and monitoring

Every resource the deployment creates carries the tag `matillion:deployment-id` with the value of `name`. It is set through the resource tags and the provider default tags. The narrowed deployment policies scope their statements with `aws:RequestTag/matillion:deployment-id` and `aws:ResourceTag/matillion:deployment-id`, using `name` as the value. A `matillion:deployment-id` key in `tags` is overridden by `name`.

## Quick Start

### 1. Clone and Navigate

```bash
git clone <repository-url>
cd poc-agent-deployment/runner/aws/eks
```

### 2. Configure Variables

Create or edit `terraform.tfvars`:

```hcl
# AWS Configuration
region = "us-east-1"
name   = "matillion-runner-eks"

# EKS Cluster Configuration
desired_node_count    = 3
is_private_cluster    = false
authorized_ip_ranges  = ["203.0.113.10/32"]  # Replace with your own CIDR blocks; required when is_private_cluster = false

# Networking Configuration
use_existing_vpc      = false
existing_vpc_id       = ""
cidr_block           = "10.0.0.0/16"  # Required. Use "172.5.0.0/16" for deployments created before DPC-59974 that never set it
use_existing_subnet   = false
existing_subnet_ids   = []

# Resource Tags
tags = {
  Environment = "production"
  Project     = "matillion-runner"
  Team        = "data-platform"
}
```

### 3. Deploy EKS Infrastructure

```bash
# Initialize Terraform
terraform init

# Review deployment plan
terraform plan

# Deploy EKS cluster and supporting infrastructure
terraform apply
```

### 4. Configure kubectl Access

```bash
# Configure kubectl to access the EKS cluster
aws eks update-kubeconfig --region <your-region> --name <cluster-name>

# Verify cluster access
kubectl get nodes
kubectl get namespaces
```

#### Cluster administrators

The cluster is created with `authentication_mode = "API_AND_CONFIG_MAP"`, the default of the `authentication_mode` variable. In this mode EKS accepts both access entries and the `aws-auth` ConfigMap.

The IAM principal that runs `terraform apply` is made a cluster administrator through an EKS access entry (`bootstrap_cluster_creator_admin_permissions = true` in `modules/aws/eks/main.tf`). No other principal has access by default, including AWS account administrators.

To grant cluster admin to other IAM roles or users, set `additional_admin_principal_arns`. Each ARN gets an access entry with `AmazonEKSClusterAdminPolicy` at cluster scope:

```hcl
additional_admin_principal_arns = [
  "arn:aws:iam::111122223333:role/platform-admins",
  "arn:aws:iam::111122223333:role/aws-reserved/sso.amazonaws.com/eu-west-1/AWSReservedSSO_AdministratorAccess_0123456789abcdef",
]
```

- Use the IAM role ARN (`arn:aws:iam::<account>:role/...`), not the assumed-role ARN that `aws sts get-caller-identity` prints (`arn:aws:sts::<account>:assumed-role/<role>/<session>`).
- Access entries accept a role ARN that includes its path. IAM Identity Center (SSO) roles live under the path `aws-reserved/sso.amazonaws.com/`, some with a region segment after it, so give the full ARN including the path. This differs from `aws-auth`, which does not accept paths. See "Create access entries" in the Amazon EKS user guide.
- To find the full ARN of an SSO role: `aws iam list-roles --path-prefix /aws-reserved/sso.amazonaws.com/ --query 'Roles[].Arn'`.
- Do not list the principal that runs terraform. It already has an access entry, and an IAM principal can be in only one access entry, so the apply fails.
- The variable is rejected at plan when `authentication_mode = "CONFIG_MAP"`.

Access entries can also be added after deployment, without Terraform and without editing `aws-auth`:

```bash
aws eks create-access-entry --cluster-name <cluster-name> \
  --principal-arn arn:aws:iam::111122223333:role/platform-admins

aws eks associate-access-policy --cluster-name <cluster-name> \
  --principal-arn arn:aws:iam::111122223333:role/platform-admins \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster

aws eks list-access-entries --cluster-name <cluster-name>
```

Entries created this way are not in Terraform state, so Terraform does not manage or remove them; they are deleted when the cluster is destroyed. The new administrator then runs `aws eks update-kubeconfig` as above.

Changing the mode: AWS allows `CONFIG_MAP` to `API_AND_CONFIG_MAP` to `API`, and never back. Setting `authentication_mode = "API"` makes EKS ignore `aws-auth`, so move any manual `aws-auth` mappings to access entries first. Lowering the value on an existing cluster fails at apply.

Clusters created before this configuration set `access_config` are in `CONFIG_MAP` mode. The next `terraform plan` shows an in-place update of `access_config.authentication_mode` to `API_AND_CONFIG_MAP`, which cannot be reversed. To keep `CONFIG_MAP`, set `authentication_mode = "CONFIG_MAP"` and leave `additional_admin_principal_arns` empty.

### 5. Deploy Matillion Runner with Helm

```bash
# Navigate to Helm chart directory
cd ../../helm/runner

# Install the runner using Helm
helm install matillion-runner . \
  --namespace matillion \
  --create-namespace \
  --set cloudProvider="aws" \
  --set config.oauthClientId="<your-client-id>" \
  --set config.oauthClientSecret="<your-client-secret>" \
  --set serviceAccount.roleArn="<service-account-role-arn>" \
  --set dpcAgent.dpcAgent.env.accountId="<matillion-account-id>" \
  --set dpcAgent.dpcAgent.env.agentId="<matillion-agent-id>" \
  --set dpcAgent.dpcAgent.env.matillionRegion="<matillion-region>" \
  --set dpcAgent.dpcAgent.image.repository="public.ecr.aws/matillion/etl-agent" \
  --set dpcAgent.dpcAgent.image.tag="current" \
  --set dpcAgent.metricsExporter.image.repository="public.ecr.aws/matillion/metrics-exporter" \
  --set dpcAgent.metricsExporter.image.tag="current"
```

The release must go into the namespace that the module's Fargate profile covers, which is the `namespace` Terraform variable (default `matillion`). A pod in any other namespace stays `Pending` and cannot assume the IRSA role. If you set a different `namespace` in `terraform.tfvars`, use that value in place of `matillion` in every `--namespace` and `-n` in this README.

> **Handling credentials safely:** The `--set` flags above place the OAuth client secret in your shell history. For real deployments, prefer a values file (e.g., `helm-values.yaml`) passed via `--values helm-values.yaml`. **That file must never be committed.** Either keep it outside the repo, name it to match an existing `.gitignore` pattern (e.g., place secrets in a `.env` file referenced by your CI), or add your specific override filename to `.gitignore` before creating it. For production, consider AWS Secrets Manager + the AWS Secrets Store CSI Driver, or sealed-secrets, instead of any local file.

### 6. Verify Deployment

```bash
# Check pod status
kubectl get pods -n matillion -l app.kubernetes.io/name=matillion-runner

# View pod logs
kubectl logs -n matillion -l app.kubernetes.io/name=matillion-runner -c matillion-runner-pods

# Check service status
kubectl get services -n matillion

# View HPA status (if enabled)
kubectl get hpa -n matillion
```

> **Note on initial HPA state:** Immediately after deployment, `kubectl get hpa -n matillion` may report `TARGETS: <unknown>/<threshold>` for 1–2 minutes. This is expected — Prometheus has to complete its first scrape cycle and the custom-metrics adapter has to relist the new pods before the HPA can read the metric. The state resolves on its own; no action required. If it persists past 5 minutes, check `kubectl exec -n prometheus deploy/prometheus -- wget -qO- http://localhost:9090/api/v1/targets` for scrape errors.

## Configuration Options

### EKS Cluster Configuration

#### Development Environment
```hcl
desired_node_count    = 2
is_private_cluster    = false
authorized_ip_ranges  = ["203.0.113.10/32"]  # Replace with your own CIDR blocks

# Node instance types (managed by module)
# Typically: t3.medium or t3.large for dev
```

#### Production Environment
```hcl
desired_node_count    = 5
is_private_cluster    = true
authorized_ip_ranges  = ["10.0.0.0/8", "172.16.0.0/12"]

# Node instance types (managed by module)
# Typically: m5.large, m5.xlarge, or c5.xlarge for production
```

### Networking Configuration

#### Existing VPC Usage

**IMPORTANT**: When using existing infrastructure with EKS Fargate, you must provide **private subnets** with NAT gateway access. Fargate requires private subnets and will fail to provision if public subnets are provided.

##### Using Existing VPC with Existing Subnets
```hcl
use_existing_vpc      = true
existing_vpc_id       = "vpc-12345678"
use_existing_subnet   = true
cidr_block            = "10.0.0.0/16"  # Required but not used with an existing VPC

# CRITICAL: These MUST be private subnets with NAT gateway access for Fargate
existing_subnet_ids   = [
  "subnet-12345678",  # Private subnet AZ-a (with NAT gateway route)
  "subnet-87654321",  # Private subnet AZ-b (with NAT gateway route)
  "subnet-11111111"   # Private subnet AZ-c (with NAT gateway route)
]
```

**Subnet Requirements for Fargate**:
- Subnets MUST be private (not directly routed to Internet Gateway)
- Subnets MUST have a route to a NAT Gateway for outbound internet access
- Subnets MUST be in at least 2 different availability zones
- Each subnet's route table should have: `0.0.0.0/0` → `nat-xxxxx`

**To verify your subnets meet the requirements**:
```bash
# Check if subnet is private (should NOT have map_public_ip_on_launch)
aws ec2 describe-subnets --subnet-ids subnet-12345678 \
  --query 'Subnets[0].MapPublicIpOnLaunch'

# Check route table has NAT gateway route
ROUTE_TABLE_ID=$(aws ec2 describe-route-tables \
  --filters "Name=association.subnet-id,Values=subnet-12345678" \
  --query 'RouteTables[0].RouteTableId' --output text)

aws ec2 describe-route-tables --route-table-ids $ROUTE_TABLE_ID \
  --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`]'
# Should show NatGatewayId, NOT GatewayId (igw-xxxx)
```

##### Using Existing VPC but Creating New Subnets
```hcl
use_existing_vpc      = true
existing_vpc_id       = "vpc-12345678"
use_existing_subnet   = false
cidr_block           = "10.0.0.0/16"  # Required but not used: subnets are carved from the existing VPC's CIDR

# Terraform will create within the existing VPC:
# - 2 public subnets with Internet Gateway access
# - 2 private subnets with NAT Gateway access
# - NAT Gateways and Elastic IPs
# - Route tables for both public and private subnets
```

#### New VPC Creation
```hcl
use_existing_vpc      = false
cidr_block           = "10.0.0.0/16"

# Terraform will create:
# - New VPC with specified CIDR block
# - Internet Gateway
# - 2 public subnets (10.0.0.0/24, 10.0.1.0/24)
# - 2 private subnets (10.0.2.0/24, 10.0.3.0/24)
# - 2 NAT Gateways (one per AZ for high availability)
# - 2 Elastic IPs for NAT Gateways
# - Public route table (routes to Internet Gateway)
# - 2 private route tables (route to respective NAT Gateways)
```

**Network Architecture**:
```
VPC (10.0.0.0/16)
├── Public Subnet 1 (10.0.0.0/24) → Internet Gateway
│   └── NAT Gateway 1
├── Public Subnet 2 (10.0.1.0/24) → Internet Gateway
│   └── NAT Gateway 2
├── Private Subnet 1 (10.0.2.0/24) → NAT Gateway 1 (for Fargate)
└── Private Subnet 2 (10.0.3.0/24) → NAT Gateway 2 (for Fargate)
```

#### Upgrading deployments that did not set `cidr_block`

`cidr_block` has no default. Releases before DPC-59974 defaulted it to `172.5.0.0/16`, DPC-59974 changed the default to `10.0.0.0/16`, and this release removes the default.

A deployment that never set `cidr_block` now fails at plan with `Error: No value for required variable` for `cidr_block`. Nothing is created, changed or destroyed.

A deployment with `use_existing_vpc = false` must set the value its VPC was created with. For deployments created before DPC-59974 that is the old default:

```hcl
cidr_block = "172.5.0.0/16"
```

A deployment created on a release with the `10.0.0.0/16` default sets `cidr_block = "10.0.0.0/16"`. If unsure, read the `cidr_block` field of the VPC in state:

```bash
terraform state show 'module.deployment.aws_vpc.main_vpc[0]'
```

Confirm `terraform plan` shows no change to `aws_vpc` before applying. A VPC CIDR cannot be changed in place, so setting a different value replaces the VPC and everything in it.

Deployments with `use_existing_vpc = true` also get the error, because the input is required in both modes, but the value is not used. Set any valid CIDR block, conventionally the existing VPC's CIDR.

`10.0.0.0/16` is a common VPC range. For a new deployment that will be peered or attached to a Transit Gateway, set `cidr_block` to a range that does not overlap the networks it connects to.

#### Upgrading deployments that relied on the default `authorized_ip_ranges`

`authorized_ip_ranges` no longer defaults to `["0.0.0.0/0"]`. It has no default and must be set when `is_private_cluster = false`. A deployment with `is_private_cluster = false` that does not set it fails at plan with:

```
authorized_ip_ranges must be set when is_private_cluster = false. Use ["<your-office-ip>/32"], or ["0.0.0.0/0"] to allow any address.
```

Set the CIDR blocks that need to reach the public endpoint. To keep the previous behaviour, with no plan change, set:

```hcl
authorized_ip_ranges = ["0.0.0.0/0"]
```

Deployments with `is_private_cluster = true` (the default), and deployments that already set `authorized_ip_ranges`, are unaffected.

#### Upgrading deployments created before CoreDNS became an EKS addon

Earlier versions of the module patched the cluster's self-managed CoreDNS deployment with `kubectl` from a `local-exec` provisioner. CoreDNS is now managed as the `coredns` EKS addon, with the Fargate toleration supplied through the addon configuration. `kubectl` and the AWS CLI are no longer needed on the machine running Terraform for this step.

On an existing cluster, `terraform plan` shows `terraform_data.coredns_fargate_patch` being destroyed (no change to the cluster) and `aws_eks_addon.coredns` being created. The addon is created with `resolve_conflicts_on_create = "OVERWRITE"`, so EKS takes over the existing CoreDNS deployment and replaces its configuration with the addon's. Any manual changes to that deployment, such as replica count, resource requests or a customised Corefile, are overwritten. Record them before applying and re-apply them through the addon `configuration_values` if they are still needed.

#### Upgrading to a version with the `matillion:deployment-id` tag

The next `terraform plan` shows an in-place update to `tags` and `tags_all` on every tagged resource. No resource is replaced.

The identity running the apply needs the tagging actions for those resource types, for example `ec2:CreateTags`, `iam:TagRole`, `iam:TagPolicy`, `kms:TagResource`, `eks:TagResource`, `ecs:TagResource`, `logs:TagResource` and `secretsmanager:TagResource`.

A deployment that set `matillion:deployment-id` in `tags` to a value other than `name` has that value replaced.

### Runner Configuration with Helm

Create a custom values file (`values-production.yaml`):

```yaml
cloudProvider: "aws"

config:
  oauthClientId: "<your-client-id>"
  oauthClientSecret: "<your-client-secret>"

serviceAccount:
  roleArn: "<service-account-role-arn>"

# Pick a t-shirt size — drives the runner container's requests/limits via the
# runnerSizes map in values.yaml. Override individual values with
# dpcAgent.dpcAgent.resources if needed.
runnerSize: medium  # small | medium | large | xlarge

dpcAgent:
  replicas: 3
  dpcAgent:
    env:
      accountId: <your-matillion-account-id>
      agentId: <your-unique-agent-id>
      matillionRegion: <your-matillion-region>
    image:
      repository: public.ecr.aws/matillion/etl-agent
      tag: "current"
    # resources: {} → derived from runnerSize. Set to override the size map whole.
  metricsExporter:
    image:
      repository: public.ecr.aws/matillion/metrics-exporter
      tag: "current"
    resources:
      requests:
        cpu: "500m"
        memory: 512Mi
      limits:
        cpu: "1000m"
        memory: 1024Mi

# Horizontal Pod Autoscaler configuration
hpa:
  minReplicas: 2
  maxReplicas: 10
  metrics:
    target:
      averageValue: "16"  # See "Sizing the HPA target" below
      type: AverageValue

# Network security
networkPolicy:
  enabled: true
  allowHttp: true
```

Deploy with custom values:

```bash
helm install matillion-runner . -f values-production.yaml \
  --namespace matillion \
  --create-namespace
```

### Sizing the HPA target (`averageValue`)

`hpa.metrics.target.averageValue` is the **target number of in-flight tasks per runner pod** the HPA aims for — not a CPU/memory percentage.

- **Hard cap: 20.** Each runner instance runs a maximum of 20 concurrent tasks. Values above 20 mean the HPA can never reach the target — pods will saturate before the HPA reacts.
- **Recommended range: 15–17:**
  - `15` — **proactive** (spiky / latency-sensitive workloads, more headroom, higher cost)
  - `16` — **balanced** (recommended default)
  - `17` — **reactive** (steady workloads, some queueing acceptable, lower cost)
- For dev/test EKS clusters, pick a much lower value (e.g. `5`) so small workloads trigger scale events.

### Zone resilience

The EKS node group already spans the availability zones of the subnets it is
given, so the nodes are zone-spread by default. That alone does not spread the
*replicas* — without a topology spread constraint the scheduler is free to stack
them all in one zone. Both chart settings are opt-in:

```yaml
topologySpread:
  enabled: true          # spread replicas across zones
podDisruptionBudget:
  enabled: true          # stop a node drain taking them all at once
```

They are only meaningful together: spreading across zones protects against a
zone outage, the budget protects against maintenance. See
`runner/helm/README.md` for the full option reference.

Health probes (`readinessProbe`, `livenessProbe`) are also available and default
to off — read the comments in `values.yaml` before enabling them, particularly
the relationship between the liveness failure window and the 12-hour termination
grace period.

## 📊 Monitoring and Observability

### CloudWatch Integration

EKS provides comprehensive CloudWatch integration:

```bash
# Enable CloudWatch Container Insights
aws eks create-addon \
  --cluster-name <cluster-name> \
  --addon-name aws-for-fluent-bit \
  --addon-version v2.21.0-eksbuild.1

# View cluster logs
aws logs describe-log-groups --log-group-name-prefix "/aws/eks/"
```

### Metrics Collection

The deployment includes a metrics exporter sidecar:

- **Runner Metrics**: Business logic and job execution metrics
- **System Metrics**: CPU, memory, network utilization
- **Kubernetes Metrics**: Pod restarts, resource usage
- **Custom Metrics**: Application-specific metrics for HPA

### Prometheus Integration (Optional)

Deploy Prometheus for advanced monitoring:

```bash
# Navigate to Prometheus Helm chart
cd ../../helm/prometheus

# Install Prometheus stack
# Install into `prometheus`: it's the namespace the module's Fargate profile
# covers. A pod in any other namespace has nowhere to run and stays Pending.
helm install prometheus . \
  --create-namespace \
  --namespace prometheus

# Access Prometheus UI (port-forward)
kubectl port-forward -n prometheus svc/prometheus-server 9090:80
```

### Log Aggregation

```bash
# View runner logs
kubectl logs -f -n matillion deployment/matillion-runner-app -c matillion-runner-pods

# View metrics exporter logs
kubectl logs -f -n matillion deployment/matillion-runner-app -c metrics-exporter

# Stream all logs
kubectl logs -f -n matillion -l app.kubernetes.io/name=matillion-runner --all-containers=true
```

## 🔒 Security Configuration

### IAM Roles for Service Accounts (IRSA)

The deployment creates:

#### EKS Service Account Role
- Allows pods to assume AWS IAM roles
- Provides access to AWS services (S3, Secrets Manager)
- Follows principle of least privilege

```bash
# View service account
kubectl describe serviceaccount matillion-runner-sa -n matillion

# Check role annotation
kubectl get serviceaccount matillion-runner-sa -n matillion -o yaml
```

The role's trust policy names two service accounts exactly, both in one namespace, and
matches nothing else. A service account with any other name or in any other namespace
cannot assume the role. The names come from these Terraform variables, whose defaults
match `helm install matillion-runner` into the `matillion` namespace:

| Variable | Default | Must match |
|----------|---------|------------|
| `namespace` | `matillion` | The namespace passed to `helm install --namespace` |
| `service_account_name` | `matillion-runner-sa` | `serviceAccount.name` |
| `script_runner_service_account_name` | `matillion-runner-script-runner-sa` | `scriptRunner.serviceAccount.name`, or `<release>-script-runner-sa` when that is empty and the release name contains `matillion-runner` |

If you install under a different release name or namespace, set these variables in
`terraform.tfvars` and run `terraform apply` before `helm install`. Changing them updates
the existing role's trust policy in place; the role ARN does not change.

#### Clusters that do not use IRSA

The Terraform in this directory provisions IRSA, and the chart defaults to it.
Not every EKS cluster works that way: platforms that manage EKS on your behalf
may assign AWS permissions to the **EC2 node instance profile** and share them
across every pod on the node — DuploCloud does this per tenant. Clusters
predating IRSA have the same shape.

The chart supports it with `serviceAccount.credentialSource=node`, which renders
the service account without a role-arn annotation so the AWS SDK falls through
to IMDS. If you also want the chart to leave the account itself alone — because
the platform creates its own — add `serviceAccount.create=false` and set
`serviceAccount.name` to the existing account:

```bash
helm upgrade --install matillion-runner ./runner \
  --namespace matillion \
  --create-namespace \
  --set serviceAccount.create=false \
  --set serviceAccount.name=duploservices-mytenant \
  --set serviceAccount.credentialSource=node \
  --set serviceAccount.roleArn=""
```

In that configuration nothing in this Terraform is used for pod identity: the
IRSA role it creates is simply unassumed, and the permissions the runner
actually has are whatever the node profile carries. Confirm that profile grants
the S3 actions listed in `runner/helm/README.md` → *AWS credential source*.

> **Leaving `serviceAccount.roleArn` empty is not a way to select the node
> profile.** While the annotation is present the EKS pod identity webhook
> injects `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`, and the web-identity
> provider is consulted *before* IMDS. An annotation naming a role the pod
> cannot assume fails outright rather than falling back — which is why
> `credentialSource` is an explicit switch. Symptom if you get this wrong:
> `AccessDenied` or `WebIdentityErr` on the runner's first S3 call, with a
> correct-looking node profile attached.

#### Pre-created runner access policy

By default the module creates an IAM policy named `DataProductivityCloudAccess-<salt>` for each deployment and attaches it to the IRSA role. The principal that runs `terraform apply` therefore needs `iam:CreatePolicy`, `iam:DeletePolicy` and `iam:TagPolicy`. An `iam:PolicyARN` allow-list on `iam:AttachRolePolicy` can only match that policy by a name pattern such as `DataProductivityCloudAccess-*`, and a name pattern does not constrain what the policy contains.

To avoid this, an administrator creates the policy once per AWS account and each deployment attaches it by ARN. The deployment principal does not create it, and one policy can serve every deployment in the account. Save this document as `dpc-policy.json`. It is identical to the policy the module creates:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:ListBucket",
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:GetBucketLocation",
        "s3:ListAllMyBuckets"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "secretsmanager:GetSecretValue",
        "secretsmanager:PutSecretValue",
        "secretsmanager:UpdateSecret",
        "secretsmanager:DeleteSecret",
        "secretsmanager:CreateSecret",
        "secretsmanager:ListSecrets"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "redshift:CreateUser",
        "redshift:AlterUser",
        "redshift:CreateDatabase",
        "redshift:AlterDatabase",
        "redshift:CreateSchema",
        "redshift:ModifyClusterIamRoles"
      ],
      "Resource": "*"
    }
  ]
}
```

Create it:

```bash
aws iam create-policy \
  --policy-name DataProductivityCloudAccess \
  --description "Policy for Maia with S3, Secrets Manager, and Redshift permissions" \
  --policy-document file://dpc-policy.json
```

Then set its ARN in `terraform.tfvars`:

```hcl
dpc_policy_arn = "arn:aws:iam::<account-id>:policy/DataProductivityCloudAccess"
```

With `dpc_policy_arn` set, the module creates no policy and attaches the supplied ARN to the IRSA role. Destroying the deployment detaches the policy and does not delete it.

The deployment policy can then allow-list three fixed ARNs. Use this statement in place of the attach allow-list statement in the EKS deployment policy, and remove `iam:CreatePolicy`, `iam:DeletePolicy` and `iam:TagPolicy`:

```json
{
  "Sid": "IamAttachAllowListOnly",
  "Effect": "Allow",
  "Action": ["iam:AttachRolePolicy", "iam:DetachRolePolicy"],
  "Resource": "arn:aws:iam::<account-id>:role/<name>-*",
  "Condition": {
    "ArnEquals": {
      "iam:PolicyARN": [
        "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy",
        "arn:aws:iam::aws:policy/AmazonEKSFargatePodExecutionRolePolicy",
        "arn:aws:iam::<account-id>:policy/DataProductivityCloudAccess"
      ]
    }
  }
}
```

`<name>` is the `name` variable. The module names its three roles `<name>-eks-role-<salt>`, `<name>-fargate-pod-execution-role-<salt>` and `<name>-service-account-role-<salt>`.

The complete deployment policy for this path, with the statement above in place, is published as two files: [deploy-policy-1.json](./deploy-policy-1.json) and [deploy-policy-2.json](./deploy-policy-2.json). It applies only when `dpc_policy_arn` is set. It does not allow `iam:CreatePolicy`, so a deployment that leaves `dpc_policy_arn` unset fails under it when the module creates `DataProductivityCloudAccess-<salt>`.

Replace the placeholders in both files before you create the policies:

- `<ACCOUNT_ID>`: the 12-digit ID of the AWS account you deploy into.
- `<REGION>`: the region you deploy into, the same value as `region`.
- `<NAME>`: the value of `name`. The policy scopes its statements to resources whose names start with `<NAME>-` and to resources tagged `matillion:deployment-id` with the value `<NAME>`. This configuration sets that tag from `name`. Use lower case for `name`: the log bucket name is lower-cased, and the policy's S3 statement matches `<NAME>-*` exactly.

If you created the access policy under a name other than `DataProductivityCloudAccess`, change the third ARN in `IamAttachAllowListOnly` in deploy-policy-2.json to match `dpc_policy_arn`.

A customer managed policy is limited to 6,144 characters, not counting whitespace. The complete policy is over that limit even before the placeholders are replaced, so it is published as two customer managed policies. Create both and attach both to the identity that runs Terraform. Each file stays under the limit for any `name` short enough for the role names this configuration creates (an IAM role name is limited to 64 characters). Check the size of each file after replacing the placeholders:

```bash
jq -c . deploy-policy-1.json | tr -d '\n' | wc -c
jq -c . deploy-policy-2.json | tr -d '\n' | wc -c
```

The policy covers a deployment with the default inputs and `dpc_policy_arn` set. It does not cover these, so grant the extra permissions separately if you use them:

- `additional_admin_principal_arns` set: the EKS access entries and access policy associations (`eks:CreateAccessEntry`, `eks:DescribeAccessEntry`, `eks:DeleteAccessEntry`, `eks:AssociateAccessPolicy`, `eks:DisassociateAccessPolicy`, `eks:ListAssociatedAccessPolicies`, and `eks:TagResource` on the access entry).
- `enable_sqs_pipeline_trigger = true`: the SQS queues, DynamoDB table, Lambda function and event source mapping, SNS topic, CloudWatch alarms, the Lambda log group, and the managed policies attached to the adapter role.
- `use_existing_vpc = true`: the policy allows creating subnets, route tables, NAT gateways and security groups in a VPC only when the VPC carries the `matillion:deployment-id` tag with the value `<NAME>`.
- An S3 remote state backend (`backend.tf`): the state bucket and lock table need their own permissions.
- Updating an existing deployment: the policy has no `eks:UpdateAddon` and no untag actions (`ec2:DeleteTags`, `iam:UntagRole`, `eks:UntagResource`, `kms:UntagResource`, `secretsmanager:UntagResource`, `iam:UntagOpenIDConnectProvider`).
- Opting an existing deployment in to `dpc_policy_arn`: that apply needs the extra permissions described in the opt-in note below.

The policy was audited against an earlier version of this configuration, before the CoreDNS addon, the `access_config` block and the `matillion:deployment-id` tag were added. It has been checked against the resources this configuration creates, but has not yet been verified with an apply, plan and destroy of this configuration with `dpc_policy_arn` set.

Deployments that do not set `dpc_policy_arn` see no plan change. When an existing deployment opts in, `terraform plan` shows `aws_iam_policy.dpc_policy[0]` (`DataProductivityCloudAccess-<salt>`) destroyed and `aws_iam_role_policy_attachment.service_account_dpc_policy` replaced, because a change of `policy_arn` forces replacement. Between the removal of the old attachment and the creation of the new one, the IRSA role has no access policy, so runner calls to S3, Secrets Manager and Redshift made with IRSA credentials can fail. Apply in a quiet period.

The opt-in apply detaches and deletes the old `DataProductivityCloudAccess-<salt>` policy. Run it with a deployment policy that still allows `iam:DetachRolePolicy` on that policy and `iam:DeletePolicy`, and that also allows `iam:AttachRolePolicy` on the pre-created ARN. The `DataProductivityCloudAccess-*` pattern does not match the unsuffixed name, so add the pre-created ARN for this apply. Switch to the statement above after that apply.

### Pod Security Standards

The deployment implements security best practices:

```yaml
# Security context (from deployment template)
securityContext:
  runAsNonRoot: true
  runAsUser: 65534
  runAsGroup: 65534
  fsGroup: 65534
  seccompProfile:
    type: RuntimeDefault

# Container security
containers:
  securityContext:
    allowPrivilegeEscalation: false
    runAsNonRoot: true
    capabilities:
      drop:
        - ALL
```

### Network Policies

When enabled, network policies restrict pod communication:

```yaml
# Enable network policies in values file
networkPolicy:
  enabled: true
  prometheusNamespace: prometheus
  allowHttp: true
```

### Secrets Management

```bash
# OAuth credentials stored in Kubernetes secrets
kubectl get secrets -n matillion -l app.kubernetes.io/name=matillion-runner

# View secret (base64 encoded)
kubectl describe secret matillion-runner-config -n matillion
```

## Operations

### Scaling Operations

#### Manual Scaling
```bash
# Scale deployment manually
kubectl scale deployment matillion-runner-app -n matillion --replicas=5

# Scale cluster nodes (via AWS CLI)
aws eks update-nodegroup-config \
  --cluster-name <cluster-name> \
  --nodegroup-name <nodegroup-name> \
  --scaling-config minSize=3,maxSize=10,desiredSize=5
```

#### Horizontal Pod Autoscaler (HPA)
```bash
# View HPA status
kubectl get hpa -n matillion

# Describe HPA details
kubectl describe hpa matillion-runner-hpa -n matillion

# Monitor scaling events
kubectl get events -n matillion --sort-by=.metadata.creationTimestamp
```

#### Cluster Autoscaler (Optional)
```bash
# Deploy cluster autoscaler
kubectl apply -f https://raw.githubusercontent.com/kubernetes/autoscaler/master/cluster-autoscaler/cloudprovider/aws/examples/cluster-autoscaler-autodiscover.yaml

# Configure cluster name
kubectl patch deployment cluster-autoscaler \
  -n kube-system \
  -p '{"spec":{"template":{"spec":{"containers":[{"name":"cluster-autoscaler","command":["./cluster-autoscaler","--v=4","--stderrthreshold=info","--cloud-provider=aws","--skip-nodes-with-local-storage=false","--expander=least-waste","--node-group-auto-discovery=asg:tag=k8s.io/cluster-autoscaler/enabled,k8s.io/cluster-autoscaler/<cluster-name>"]}]}}}}'
```

### Application Updates

#### Rolling Updates
```bash
# Run a specific runner version
helm upgrade matillion-runner . \
  --namespace matillion \
  --reuse-values \
  --set applicationImageTag=<runner version>

# Monitor rollout
kubectl rollout status deployment/matillion-runner-app -n matillion

# View rollout history  
kubectl rollout history deployment/matillion-runner-app -n matillion
```

#### Rollback Operations

`kubectl rollout undo` and `helm rollback` can't undo a runner update while the
image tag is `current` or `stable`: every revision uses the same tag, so the
pods pull the new version again. To go back to the previous runner version, pin
it with `applicationImageTag` as described under "Rollback" in
`runner/helm/README.md`, which also covers finding the previous version and
removing the pin.

### Troubleshooting

#### Cluster Issues
```bash
# Check cluster status
aws eks describe-cluster --name <cluster-name>

# View cluster events
kubectl get events -A --sort-by=.metadata.creationTimestamp

# Check node status
kubectl describe nodes
```

#### Pod Issues
```bash
# Check pod status and events
kubectl describe pod <pod-name>

# View pod logs
kubectl logs <pod-name> -c <container-name>

# Execute into pod for debugging
kubectl exec -it <pod-name> -c <container-name> -- /bin/sh
```

**Runner pods stay `Pending`, or `kubectl get pods -n matillion` shows nothing.** The release was installed outside the namespace that the Fargate profile covers, which is the `namespace` Terraform variable (default `matillion`). This happens when `helm install` runs without `--namespace`: Helm then installs into the current kubectl namespace, usually `default`, where no pod can be scheduled. `helm list -A` shows the namespace each release is in. Uninstall the release from that namespace and install it again into the profile's namespace:

```bash
# Find the namespace the release is in
helm list -A

# Reinstall into the namespace the Fargate profile covers
helm uninstall matillion-runner --namespace <namespace-shown-by-helm-list>
helm install matillion-runner . --namespace matillion --create-namespace <your --set or -f flags>
```

If you changed `namespace` in `terraform.tfvars`, the `--namespace` value must match it.

#### Network Connectivity
```bash
# Test DNS resolution
kubectl run -it --rm debug --image=busybox --restart=Never -- nslookup kubernetes.default

# Test external connectivity
kubectl run -it --rm debug --image=curlimages/curl --restart=Never -- curl -I https://api.matillion.com

# Check service endpoints
kubectl get endpoints
```

#### Resource Issues
```bash
# Check resource usage
kubectl top nodes
kubectl top pods

# Check resource quotas
kubectl describe resourcequota

# View HPA metrics
kubectl get --raw /apis/metrics.k8s.io/v1beta1/pods
```

## Script runner sizing and scaling

How many sessions a pod holds, how many pods to run, and when to turn on the
HPA are the same on every cloud. They're in
[Sizing the script runner](../../helm/README.md#sizing-the-script-runner). This
section covers what is specific to EKS.

- **No node headroom to plan.** This module runs the `matillion`,
  `kube-system` and `prometheus` namespaces on **Fargate**, which gives each pod
  its own capacity. Scaling out never waits on a node autoscaler; each new pod
  takes the normal Fargate start time instead, usually under a minute before
  sshd is ready. On a cluster with your own node groups, the HPA needs
  Karpenter or Cluster Autoscaler to add nodes, or the new pods stay Pending.
- **Fargate sizes the pod from its requests, not its limits**, rounded up to
  the nearest supported CPU and memory combination, and bills that. Check what
  a pod actually got in its `CapacityProvisioned` annotation. A `small` script
  runner therefore gets about 1 vCPU, not the 2 vCPU limit, so there's no CPU
  burst: a burst of script starts takes roughly twice the times in the sizing
  guide. Where many scripts start together, size up for CPU rather than
  counting on the limit.
- **Prometheus runs in the `prometheus` namespace**, the one the Fargate
  profile covers (see [Prometheus Integration](#prometheus-integration-optional)).
  Install the runner chart
  with `networkPolicy.prometheusNamespace=prometheus`, and the prometheus chart
  with `networkPolicy.additionalScrapeNamespaces={matillion}`. Fargate pods
  don't enforce NetworkPolicy, so both settings take effect only if the same
  release later runs on EC2 nodes, but they keep the config correct for that
  case.
- **metrics-server isn't installed, and the script runner HPA doesn't need
  it.** It scales on `script_runner_active_sessions` through the prometheus
  adapter, not on CPU.

## Cost Optimization

### EKS Pricing Components

1. **EKS Control Plane**: $0.10/hour per cluster
2. **EC2 Worker Nodes**: Standard EC2 pricing
3. **EBS Storage**: For persistent volumes
4. **Data Transfer**: Cross-AZ and internet egress

### Optimization Strategies

#### Right-Sizing Instances
```bash
# Monitor node utilization
kubectl top nodes

# Check pod resource requests vs usage
kubectl describe pod <pod-name> | grep -A 5 "Resource"
```

#### Spot Instances for Worker Nodes
```hcl
# Configure spot instances (in module)
node_groups = {
  spot = {
    instance_types = ["m5.large", "m5.xlarge", "c5.large"]
    capacity_type  = "SPOT"
    min_size       = 1
    max_size       = 10
    desired_size   = 3
  }
}
```

#### Scheduled Scaling
```bash
# Use CronJobs for scheduled scaling
kubectl create cronjob scale-down -n matillion --image=bitnami/kubectl \
  --schedule="0 18 * * *" -- kubectl scale deployment matillion-runner-app --replicas=1

kubectl create cronjob scale-up -n matillion --image=bitnami/kubectl \
  --schedule="0 8 * * *" -- kubectl scale deployment matillion-runner-app --replicas=3
```

#### Resource Optimization

The chart's `runnerSize` selects from a curated map (see `runner/helm/README.md`):

| `runnerSize` | Requests | Limits | Recommended EKS node |
|---|---|---|---|
| `small` | 1 vCPU / 4 GiB | 2 vCPU / 4 GiB | `m5.large` |
| `medium` | 2 vCPU / 8 GiB | 4 vCPU / 8 GiB | `m5.xlarge` |
| `large` | 4 vCPU / 16 GiB | 8 vCPU / 16 GiB | `m5.2xlarge` |
| `xlarge` | 8 vCPU / 32 GiB | 16 vCPU / 32 GiB | `m5.4xlarge` |

Pick the smallest size that fits your peak working set. To bypass the map, set `dpcAgent.dpcAgent.resources` directly — it replaces the size-derived block whole.

## Limitations and Considerations

### EKS Limitations

- **Control Plane Cost**: $0.10/hour regardless of usage
- **Node Management**: Requires EC2 instance management
- **Complexity**: Higher operational overhead than ECS Fargate
- **Learning Curve**: Requires Kubernetes knowledge

### Kubernetes Considerations

#### Pod Disruption Budgets
```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: matillion-runner-pdb
  namespace: matillion
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: matillion-runner
```

#### Resource Limits

Use `runnerSize` for the standard sizes (see [Resource Optimization](#resource-optimization)). For ephemeral-storage limits or non-standard combinations, override `dpcAgent.dpcAgent.resources`:

```yaml
runnerSize: small  # ignored when resources is non-empty
dpcAgent:
  dpcAgent:
    resources:
      requests:
        cpu: "1"
        memory: "4Gi"
      limits:
        cpu: "2"
        memory: "4Gi"
        ephemeral-storage: "10Gi"
```

## Migration and Upgrades

### EKS Version Upgrades

```bash
# Check current version
aws eks describe-cluster --name <cluster-name> --query cluster.version

# Upgrade control plane
aws eks update-cluster-version \
  --name <cluster-name> \
  --kubernetes-version <new-version>

# Upgrade node groups
aws eks update-nodegroup-version \
  --cluster-name <cluster-name> \
  --nodegroup-name <nodegroup-name> \
  --kubernetes-version <new-version>
```

### Migration from ECS

If migrating from ECS Fargate:

1. **Parallel Deployment**: Deploy EKS alongside existing ECS
2. **Data Migration**: Ensure data consistency during transition
3. **DNS Cutover**: Update routing to point to EKS services
4. **Monitoring**: Verify metrics and logging work correctly
5. **Cleanup**: Remove ECS resources after validation

## 🧹 Cleanup

### Remove Application
```bash
# Uninstall Helm chart
helm uninstall matillion-runner --namespace matillion

# Remove monitoring (if installed)
helm uninstall prometheus -n prometheus
kubectl delete namespace prometheus
```

### Destroy Infrastructure
```bash
# Destroy EKS cluster and resources
terraform destroy

# Verify cleanup
aws eks list-clusters
aws ec2 describe-instances --filters "Name=tag:kubernetes.io/cluster/<cluster-name>,Values=owned"
```

> **Re-deploying after `terraform destroy`:** The module uses a `random_string` resource to suffix every resource name (cluster, IAM roles, S3 bucket, KMS key, etc.). After a `destroy` + `apply` cycle, a **new salt is generated** and all resource ARNs change. You must re-fetch outputs and update anything that referenced the old ARNs:
> ```bash
> terraform output service_account_role_arn   # paste into your Helm values
> terraform output auth_config_command        # re-run to refresh kubeconfig
> ```
> Helm releases will need to be re-installed (or `helm upgrade matillion-runner <chart> --namespace matillion --reuse-values --set serviceAccount.roleArn=<new-arn>`). This is expected behavior — the salt prevents name collisions when multiple environments share an account.

### Manual Cleanup (if needed)
```bash
# Force delete stuck resources
kubectl delete pod <pod-name> --force --grace-period=0

# Remove finalizers from stuck namespaces
kubectl patch namespace <namespace> -p '{"metadata":{"finalizers":null}}'

# Clean up AWS Load Balancers (if any were created)
aws elbv2 describe-load-balancers --query 'LoadBalancers[?contains(LoadBalancerName, `<cluster-name>`)]'
```

## Support and Troubleshooting

### Common Issues

#### ImagePullBackOff
```bash
# Check image repository and credentials
kubectl describe pod <pod-name>

# Verify image exists
docker pull public.ecr.aws/matillion/etl-agent:current
```

#### OOMKilled Pods
```bash
# Check memory usage and limits
kubectl describe pod <pod-name>
kubectl top pod <pod-name>

# Increase memory limits in values file
```

#### CrashLoopBackOff
```bash
# Check application logs
kubectl logs <pod-name> -c <container-name> --previous

# Check liveness/readiness probes
kubectl describe pod <pod-name>
```

### Getting Help

1. **Kubernetes Documentation**: [kubernetes.io](https://kubernetes.io/docs/)
2. **AWS EKS Documentation**: [AWS EKS Guide](https://docs.aws.amazon.com/eks/)
3. **Helm Documentation**: [helm.sh](https://helm.sh/docs/)
4. **GitHub Issues**: Report deployment-specific problems

## Additional Resources

- [Amazon EKS Best Practices Guide](https://aws.github.io/aws-eks-best-practices/)
- [Kubernetes Production Best Practices](https://kubernetes.io/docs/setup/best-practices/)
- [AWS EKS Pricing Calculator](https://calculator.aws/#/createCalculator/EKS)
- [Terraform AWS EKS Module](https://registry.terraform.io/modules/terraform-aws-modules/eks/aws/latest)
- [Helm Chart Development Guide](https://helm.sh/docs/chart_template_guide/)

## ⚖️ Comparison with ECS Fargate

| Feature | EKS | ECS Fargate |
|---------|-----|-------------|
| **Kubernetes Native** | Y | N |
| **Sidecar Containers** | Y | N |
| **Advanced Scaling** | Y (HPA/) | N |
| **Operational Complexity** | High | Low |
| **Cost** | Higher (control plane + nodes) | Lower (task-based) |
| **Ecosystem** | Rich (CNCF) | AWS-specific |
| **Metrics Collection** | Advanced | Basic |
| **Multi-cloud Portability** | Y | N |

Choose EKS when you need the full power of Kubernetes, advanced scaling capabilities, comprehensive metrics collection with sidecars, or plan to leverage the broader Kubernetes ecosystem.