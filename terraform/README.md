# Terraform: VPC, EKS, ingress, Argo CD and DNS

Creates a new VPC, an Amazon EKS cluster with one managed node group and core add-ons, the
AWS Load Balancer Controller with one shared ALB for the whole cluster, a default gp3
StorageClass, and Argo CD with a root Application. Argo CD then deploys everything in
`../clusters/eks` (kube-prometheus-stack, nginx demo, Jenkins).

## What it creates

| File | Resources |
|---|---|
| `vpc.tf` | VPC across 3 AZs, private subnets (/20) for nodes and pods, public subnets (/24) for load balancers, internet gateway, NAT gateway, subnet tags for the AWS Load Balancer Controller |
| `eks.tf` | EKS control plane (cluster IAM role, security groups, KMS secret encryption, OIDC provider, created by the module), managed node group on Amazon Linux 2023 with encrypted gp3 disks, add-ons `vpc-cni`, `kube-proxy`, `coredns`, `eks-pod-identity-agent`, `aws-ebs-csi-driver` and the EBS CSI IAM role through Pod Identity |
| `lb-controller.tf` | AWS Load Balancer Controller (Helm chart) with its IAM role through Pod Identity, plus the `alb` IngressClass and IngressClassParams: one IngressGroup (one ALB), internet-facing, target type ip, `alb_inbound_cidrs`, and the ACM certificate in custom domain mode. Apps only set `ingressClassName: alb` |
| `storage.tf` | Default `gp3` StorageClass (encrypted, WaitForFirstConsumer, volumes tagged `eks-cluster=<cluster_name>` for cleanup) |
| `argocd.tf` | Argo CD Helm release (served at `/argocd`, dex and notifications off), its Ingress, and the root Application (argocd-apps chart) pointing at `gitops_repo_url` / `gitops_path` |
| `dns.tf` | Cloudflare DNS instead of Route 53: wildcard ACM certificate validated through Cloudflare CNAMEs, and external-dns writing app hostnames to Cloudflare. Only created with `enable_custom_domain = true` |
| `outputs.tf` | Cluster name, endpoint, CA data, OIDC URL, VPC and subnet IDs, and a ready-made `aws eks update-kubeconfig` command |

It uses the community modules [terraform-aws-modules/vpc](https://registry.terraform.io/modules/terraform-aws-modules/vpc/aws) `~> 6.8` and [terraform-aws-modules/eks](https://registry.terraform.io/modules/terraform-aws-modules/eks/aws) `~> 21.30`, with AWS provider 6.x, plus [terraform-aws-modules/eks-pod-identity](https://registry.terraform.io/modules/terraform-aws-modules/eks-pod-identity/aws) `~> 2.0` and Helm provider 3.x.

## Before you apply: values to confirm

Every default marked `# GUESS` in `variables.tf` is a placeholder. The ones that matter most:

- **region**: `us-east-2` (confirmed)
- **cluster_name**: `demo-eks`
- **kubernetes_version**: `1.36` (1.35, 1.36 and 1.37 are in EKS standard support as of December 2026)
- **vpc_cidr**: `10.0.0.0/16` (must not overlap any network you peer or VPN with)
- **Nodes**: 2 `m7i-flex.large` on-demand (min 1, max 3), 30 GiB disk. Free-tier eligible for accounts created on or after 2025-07-15; see the main README
- **alb_inbound_cidrs**: required. `../scripts/up.sh` sets it to your public IP if you don't
- **gitops_repo_url**: `https://github.com/robertchen/aws-eks-cicd-gitops.git`, branch `main`, path `clusters/eks`. Push before applying
- **single_nat_gateway**: `true` to save cost. Set `false` for production so each AZ has its own NAT.
- **endpoint_public_access_cidrs**: `0.0.0.0/0`. Narrow it to your own IP range.
- **Chart versions**: Load Balancer Controller `3.7.1`, Argo CD `10.20.9`, argocd-apps `2.0.10` (newest on 2026-12-11)
- **State backend**: local by default. An S3 backend template is commented out in `versions.tf`.

## Without a domain (default)

`enable_custom_domain = false` is the default. Terraform then skips the ACM certificate, the
Cloudflare records and external-dns, and needs no Cloudflare token. Apps are reached over plain
HTTP on the ALB's AWS hostname, for example
`http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/grafana`.

ACM can't help here: it only issues certificates for public domains you can prove you own, so
`localhost` or a made-up local name won't work. For HTTPS, register a domain (a few dollars a
year) and switch on the mode below.

A manually applied Ingress lands on the same ALB:

```bash
kubectl apply -f ../k8s/examples/sample-apps.yaml
kubectl get ingress -n demo-manual   # same ADDRESS as the Argo CD apps
curl http://<ADDRESS>/app1           # hello from app1
```

## With a domain on Cloudflare

You can switch this on later; the cluster is not rebuilt.

1. Create a Cloudflare API token with **Zone: Read** and **DNS: Edit**, limited to your zone.
2. Export it for Terraform only: `export CLOUDFLARE_API_TOKEN=...` (never put it in a file).
3. Set `enable_custom_domain = true`, `domain_name` and `cloudflare_zone_id` in `terraform.tfvars`, then run `terraform apply`.
4. After the first apply, give external-dns the token:
   `kubectl -n kube-system create secret generic cloudflare-api-token --from-literal=apiToken=$CLOUDFLARE_API_TOKEN`
   then `kubectl -n kube-system rollout restart deploy/external-dns`.
5. Nothing to change in the manifests: the certificate is set on the `alb` IngressClassParams, so the shared ALB's listener becomes HTTPS:443, and external-dns points `platform.<domain>` (from `platform_subdomain`) at it. Open `https://platform.<domain>/argocd`. external-dns runs with `policy: sync`, so the record is removed again when the Ingress is deleted.

`cloudflare_proxied = false` (default) means Cloudflare only answers DNS and users connect straight to the ALB. If you turn the proxy on, set Cloudflare SSL/TLS mode to **Full (strict)** so traffic stays encrypted and the ACM certificate is checked, and consider limiting the ALB security group to Cloudflare's IP ranges.

## Prerequisites

- Terraform 1.5.7 or newer
- AWS CLI v2, signed in to the target account (`aws sts get-caller-identity` should show the right account)
- kubectl
- IAM permissions to create VPC, EC2, EKS, IAM, KMS and CloudWatch Logs resources

## Plan and apply

`../scripts/up.sh` does all of this. By hand:

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # then edit the values, incl. alb_inbound_cidrs
terraform init
terraform plan -out=eks.tfplan
terraform apply eks.tfplan                      # takes roughly 20 minutes
```

Then connect kubectl:

```bash
$(terraform output -raw configure_kubectl)
kubectl get nodes
```

Whoever runs `apply` gets cluster-admin automatically. To give other IAM users or roles access, add them to the EKS module's `access_entries` input.

## Cost

About $0.39 an hour with the defaults (EKS control plane, 2 x m7i-flex.large, NAT gateway,
shared ALB). Breakdown and free-tier notes in the [main README](../README.md#cost).

## Tear down

Use `../scripts/destroy.sh`, not `terraform destroy` on its own. It deletes the Argo CD
Applications with a cascade first (so Argo CD removes the Ingresses and PVCs it created and
nothing re-syncs them), waits for the ALB and EBS volumes to go, destroys the cluster, sweeps
anything left in the VPC, destroys the VPC, and reports leftovers. The main README explains
each step.

A plain `terraform destroy` still removes Argo CD's own Ingress before the controller (it
depends on it), but it uninstalls Argo CD and the controller while the apps' Ingresses and
PVCs still exist. Their ALB rules, target groups, security groups and EBS volumes are then
orphaned and the VPC deletion hangs on them.

## Validation

The first version passed `terraform fmt -check` and `terraform validate` with Terraform 1.17,
AWS provider 6.75, Helm provider 3.3, Cloudflare provider 5.30, `vpc` 6.9, `eks` 21.30 and
`eks-pod-identity` 2.12. The Argo CD, storage and shared-ALB changes (December 2026) have not
been through `terraform validate` yet: run `terraform init -upgrade && terraform fmt -recursive
&& terraform validate` once (this adds the Kubernetes provider to the lock file). The GitHub
Actions workflow repeats these checks on every pull request. No `plan` or `apply` has been run
against an AWS account yet.

Commit the `.terraform.lock.hcl` file that `terraform init` creates, so everyone uses the same
provider builds. To add checksums for other platforms run
`terraform providers lock -platform=darwin_arm64 -platform=linux_amd64`.
