# Terraform: VPC, EKS, ingress and DNS

Creates a new VPC and an Amazon EKS cluster with one managed node group and core add-ons.

## What it creates

| File | Resources |
|---|---|
| `vpc.tf` | VPC across 3 AZs, private subnets (/20) for nodes and pods, public subnets (/24) for load balancers, internet gateway, NAT gateway, subnet tags for the AWS Load Balancer Controller |
| `eks.tf` | EKS control plane (cluster IAM role, security groups, KMS secret encryption, OIDC provider, created by the module), managed node group on Amazon Linux 2023 with encrypted gp3 disks, add-ons `vpc-cni`, `kube-proxy`, `coredns`, `eks-pod-identity-agent`, `aws-ebs-csi-driver` and the EBS CSI IAM role through Pod Identity |
| `lb-controller.tf` | AWS Load Balancer Controller (Helm chart, 2 replicas) with its IAM role through Pod Identity. Apps get an ALB by creating an `Ingress` with `ingressClassName: alb`, no Envoy or NGINX needed |
| `dns.tf` | Cloudflare DNS instead of Route 53: wildcard ACM certificate validated through Cloudflare CNAMEs, and external-dns writing app hostnames to Cloudflare. Only created with `enable_custom_domain = true` |
| `outputs.tf` | Cluster name, endpoint, CA data, OIDC URL, VPC and subnet IDs, and a ready-made `aws eks update-kubeconfig` command |

It uses the community modules [terraform-aws-modules/vpc](https://registry.terraform.io/modules/terraform-aws-modules/vpc/aws) `~> 6.8` and [terraform-aws-modules/eks](https://registry.terraform.io/modules/terraform-aws-modules/eks/aws) `~> 21.30`, with AWS provider 6.x, plus [terraform-aws-modules/eks-pod-identity](https://registry.terraform.io/modules/terraform-aws-modules/eks-pod-identity/aws) `~> 2.0` and Helm provider 3.x.

## Before you apply: values to confirm

Every default marked `# GUESS` in `variables.tf` is a placeholder. The ones that matter most:

- **region**: `us-east-2` (confirmed)
- **cluster_name**: `demo-eks`
- **kubernetes_version**: `1.36` (1.35, 1.36 and 1.37 are in EKS standard support as of December 2026)
- **vpc_cidr**: `10.0.0.0/16` (must not overlap any network you peer or VPN with)
- **Nodes**: 2 to 4 `t3.large` on-demand, 50 GiB disk
- **single_nat_gateway**: `true` to save cost. Set `false` for production so each AZ has its own NAT.
- **endpoint_public_access_cidrs**: `0.0.0.0/0`. Narrow it to your own IP range.
- **lb_controller_chart_version**: `1.16.0`
- **State backend**: local by default. An S3 backend template is commented out in `versions.tf`.

## Without a domain (default)

`enable_custom_domain = false` is the default. Terraform then skips the ACM certificate, the
Cloudflare records and external-dns, and needs no Cloudflare token. Apps are reached over plain
HTTP on the ALB's AWS hostname, for example
`http://k8s-demo-0123456789.us-east-2.elb.amazonaws.com/app1`.

ACM can't help here: it only issues certificates for public domains you can prove you own, so
`localhost` or a made-up local name won't work. For HTTPS, register a domain (a few dollars a
year) and switch on the mode below.

Try it with the sample apps, which share one ALB through an IngressGroup:

```bash
kubectl apply -f ../k8s/examples/sample-apps.yaml
kubectl get ingress -n demo      # ADDRESS is the ALB DNS name, ready in 2 to 3 minutes
curl http://<ADDRESS>/app1       # hello from app1
curl http://<ADDRESS>/app2       # hello from app2
```

## With a domain on Cloudflare

You can switch this on later; the cluster is not rebuilt.

1. Create a Cloudflare API token with **Zone: Read** and **DNS: Edit**, limited to your zone.
2. Export it for Terraform only: `export CLOUDFLARE_API_TOKEN=...` (never put it in a file).
3. Set `enable_custom_domain = true`, `domain_name` and `cloudflare_zone_id` in `terraform.tfvars`, then run `terraform apply`.
4. After the first apply, give external-dns the token:
   `kubectl -n kube-system create secret generic cloudflare-api-token --from-literal=apiToken=$CLOUDFLARE_API_TOKEN`
   then `kubectl -n kube-system rollout restart deploy/external-dns`.
5. On your Ingresses, add a `host:` and the HTTPS annotations shown commented out in `k8s/examples/sample-apps.yaml`, with the `acm_certificate_arn` output as the certificate.

`cloudflare_proxied = false` (default) means Cloudflare only answers DNS and users connect straight to the ALB. If you turn the proxy on, set Cloudflare SSL/TLS mode to **Full (strict)** so traffic stays encrypted and the ACM certificate is checked, and consider limiting the ALB security group to Cloudflare's IP ranges.

## Prerequisites

- Terraform 1.5.7 or newer
- AWS CLI v2, signed in to the target account (`aws sts get-caller-identity` should show the right account)
- kubectl
- IAM permissions to create VPC, EC2, EKS, IAM, KMS and CloudWatch Logs resources

## Plan and apply

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # then edit the values
terraform init
terraform plan -out=eks.tfplan
terraform apply eks.tfplan                      # takes roughly 15 to 20 minutes
```

Then connect kubectl:

```bash
$(terraform output -raw configure_kubectl)
kubectl get nodes
```

Whoever runs `apply` gets cluster-admin automatically. To give other IAM users or roles access, add them to the EKS module's `access_entries` input.

## Cost

Rough on-demand prices in `us-east-2`, December 2026, with the default settings. Check the
[EKS](https://aws.amazon.com/eks/pricing/), [EC2](https://aws.amazon.com/ec2/pricing/on-demand/),
[VPC/NAT](https://aws.amazon.com/vpc/pricing/) and [ELB](https://aws.amazon.com/elasticloadbalancing/pricing/)
pricing pages before relying on them.

| Item | Per hour |
|---|---|
| EKS control plane | $0.10 |
| 2 x `t3.large` nodes | $0.17 |
| NAT gateway (plus $0.045 per GB through it) | $0.045 |
| Public IPv4 address on the NAT gateway | $0.005 |
| 2 x 50 GiB gp3 node disks | $0.01 |
| **Platform total** | **about $0.33** |
| Shared ALB, once an Ingress exists (plus LCUs and its public IPs) | about $0.04 |

That is roughly $1.50 for a 4-hour lab session, but about $270 a month if left running. Nothing
here is free-tier eligible, so treat the cluster as disposable: create it when you need it and
destroy it when you stop. Route 53 is not used, and Cloudflare DNS is free.

## Tear down

Use `../scripts/down.sh`. It removes the load balancers and EBS volumes that Kubernetes created,
runs `terraform destroy`, and reports leftovers. To do it by hand:

```bash
terraform destroy
```

Delete every `Ingress` (for the demo: `kubectl delete -f ../k8s/examples/sample-apps.yaml`) and `LoadBalancer` service and PVCs first, because the load balancers and EBS volumes they create are not tracked by Terraform and can block VPC deletion.

## Validation

`terraform fmt -check` and `terraform validate` pass with Terraform 1.17, AWS provider 6.75,
Helm provider 3.3, Cloudflare provider 5.30, `vpc` 6.9, `eks` 21.30 and `eks-pod-identity` 2.12.
The GitHub Actions workflow repeats these checks on every pull request. No `plan` or `apply`
has been run against an AWS account yet.

Commit the `.terraform.lock.hcl` file that `terraform init` creates, so everyone uses the same
provider builds. To add checksums for other platforms run
`terraform providers lock -platform=darwin_arm64 -platform=linux_amd64`.
