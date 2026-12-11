# aws-eks-cicd-gitops

[![Terraform CI](https://github.com/robertchen/aws-eks-cicd-gitops/actions/workflows/terraform-ci.yml/badge.svg)](https://github.com/robertchen/aws-eks-cicd-gitops/actions/workflows/terraform-ci.yml)
![Terraform](https://img.shields.io/badge/Terraform-%E2%89%A51.5.7-7B42BC?logo=terraform)
![AWS EKS](https://img.shields.io/badge/AWS-EKS-FF9900?logo=amazoneks)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.36-326CE5?logo=kubernetes)

A production-style Kubernetes platform on AWS, built from scratch with infrastructure as code.
The goal of this repository is to show the whole stack end to end: networking, the EKS cluster,
ingress and TLS, DNS automation, and (next) CI/CD and observability.

## Architecture

```mermaid
flowchart LR
    user([User]) -->|"HTTPS (custom domain mode)"| cf
    user -->|"HTTP to *.elb.amazonaws.com (default mode)"| alb

    subgraph Cloudflare["Cloudflare DNS (optional)"]
        cf[DNS zone<br/>app.example.com]
    end

    subgraph AWS["AWS us-east-2"]
        acm["ACM wildcard certificate<br/>(optional)"]

        subgraph VPC["VPC 10.0.0.0/16 (3 AZs)"]
            subgraph Public["Public subnets /24"]
                alb[Application<br/>Load Balancer]
                nat[NAT gateway]
            end

            subgraph Private["Private subnets /20"]
                subgraph EKS["EKS cluster"]
                    cp[Managed control plane]
                    subgraph Nodes["Managed node group (AL2023)"]
                        lbc[AWS Load Balancer<br/>Controller]
                        edns[external-dns]
                        apps[Application pods]
                        ebs[EBS CSI driver]
                    end
                end
            end
        end
    end

    cf -->|CNAME| alb
    alb -->|target type ip| apps
    acm -.->|TLS cert| alb
    lbc -.->|creates and manages| alb
    edns -.->|writes records| cf
    acm -.->|DNS validation CNAMEs| cf
    Nodes -->|egress| nat
```

Developers only write a Kubernetes `Ingress`; the AWS Load Balancer Controller builds the ALB and
forwards traffic straight to pod IPs. Ingresses that share an
[IngressGroup](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/#group.name)
share one ALB, routed by path or host. No Envoy or NGINX ingress layer is involved.

The stack runs in one of two modes, chosen by `enable_custom_domain`:

| | Default mode (`false`) | Custom domain mode (`true`) |
|---|---|---|
| Needs | Nothing extra | A domain on Cloudflare and an API token |
| URL | `http://k8s-demo-xxxx.us-east-2.elb.amazonaws.com/app1` | `https://app1.example.com` |
| TLS | None (HTTP only) | ACM wildcard certificate, validated through Cloudflare |
| DNS | ALB's own AWS name | external-dns writes records to Cloudflare |
| Routing | By path on one shared ALB | By host or path on one shared ALB |

A domain can be added at any time later: set `enable_custom_domain = true` plus `domain_name` and
`cloudflare_zone_id`, then run `terraform apply` again. The cluster is not rebuilt.

## Tech stack

| Area | Tool | Status |
|---|---|---|
| Infrastructure as code | Terraform 1.5.7+, AWS provider 6.x, Helm provider 3.x, Cloudflare provider 5.x | Done |
| Network | Amazon VPC (3 AZs, public and private subnets, NAT) via `terraform-aws-modules/vpc` | Done |
| Kubernetes | Amazon EKS with managed node groups via `terraform-aws-modules/eks` v21 | Done |
| Workload identity | EKS Pod Identity (no IRSA trust policies to maintain) | Done |
| Storage | Amazon EBS CSI driver, encrypted gp3 volumes | Done |
| Ingress | AWS Load Balancer Controller provisioning ALBs | Done |
| TLS | AWS Certificate Manager, DNS-validated through Cloudflare (optional) | Done |
| DNS | Cloudflare + external-dns (optional) | Done |
| Repo CI | GitHub Actions: `terraform fmt` and `validate` on every PR | Done |
| CI/CD | Jenkins | Planned |
| GitOps | Continuous delivery from this repository | Planned |
| Observability | Prometheus and Grafana | Planned |

## Repository layout

```
.
├── terraform/               # VPC, EKS, add-ons, ingress and DNS
│   ├── versions.tf          # Terraform and provider versions, provider config
│   ├── variables.tf         # All inputs, with defaults
│   ├── vpc.tf               # VPC, subnets, NAT, load balancer subnet tags
│   ├── eks.tf               # EKS cluster, node group, managed add-ons, EBS CSI role
│   ├── lb-controller.tf     # AWS Load Balancer Controller (Helm + Pod Identity)
│   ├── dns.tf               # ACM certificate, Cloudflare validation, external-dns
│   ├── outputs.tf           # Cluster endpoint, kubeconfig command, cert ARN, IDs
│   └── terraform.tfvars.example
├── k8s/examples/
│   └── sample-apps.yaml     # two demo apps on one shared ALB, path routing
├── scripts/
│   ├── up.sh                # apply + kubeconfig
│   └── down.sh              # clean up Kubernetes-made AWS resources, then destroy
└── .github/workflows/
    └── terraform-ci.yml     # fmt + validate on pull requests
```

## Quick start

Prerequisites: Terraform 1.5.7 or newer, AWS CLI v2 signed in to the target account, kubectl.

```bash
git clone https://github.com/robertchen/aws-eks-cicd-gitops.git
cd aws-eks-cicd-gitops/terraform

cp terraform.tfvars.example terraform.tfvars   # edit your values
export CLOUDFLARE_API_TOKEN=...                # only with enable_custom_domain = true

../scripts/up.sh                               # apply + kubeconfig, 15 to 20 minutes

# Deploy the demo apps and open them on the ALB's DNS name
kubectl apply -f ../k8s/examples/sample-apps.yaml
kubectl get ingress -n demo                    # ADDRESS appears after 2 to 3 minutes
curl http://<ADDRESS>/app1
```

When you are done, run `../scripts/down.sh`. Full setup, the Cloudflare steps, and manual teardown are in [terraform/README.md](terraform/README.md).

## Design decisions

- **ALB through the AWS Load Balancer Controller instead of an in-cluster proxy.** One less
  component to run and patch, native AWS TLS with ACM, and traffic goes straight to pod IPs.
- **Domain optional.** The platform works end to end on the ALB's own hostname, so it can be
  tested before buying a domain. TLS and DNS automation switch on with one variable.
- **Cloudflare DNS instead of Route 53.** Free hosted zone. ACM validation records and app
  hostnames are written there automatically, by Terraform and external-dns respectively.
- **One shared ALB.** Apps join a single IngressGroup, so adding an app does not add a load
  balancer bill.
- **EKS Pod Identity instead of IRSA.** AWS permissions for the controllers are bound to service
  accounts without managing OIDC trust policies.
- **Private nodes.** Nodes and pods live only in private subnets; only the ALB and NAT gateway
  are public.
- **No secrets in git or state.** The Cloudflare token comes from an environment variable for
  Terraform and from a Kubernetes secret for external-dns. `.gitignore` keeps state, plans and
  `*.tfvars` out of the repository.
- **Community modules, pinned.** `terraform-aws-modules` for the VPC, EKS and Pod Identity,
  pinned to a minor version line.

## Lab workflow: up and down every session

The whole stack is disposable, which keeps the bill to the hours you actually use it.

```bash
./scripts/up.sh      # terraform init + apply, then aws eks update-kubeconfig (15 to 20 min)
# ... work ...
./scripts/down.sh    # safe teardown (10 to 15 min)
```

`down.sh` does more than `terraform destroy`. Load balancers and EBS volumes that Kubernetes
creates are not in Terraform state, so destroying the cluster first would orphan them and they
would keep billing. The script:

1. Deletes every Ingress and `LoadBalancer` Service, then waits until the ALBs and target groups
   tagged for this cluster are gone.
2. Deletes app namespaces and all PVCs, then waits until their EBS volumes are released.
3. Runs `terraform destroy`.
4. Lists any leftover load balancers, Kubernetes-made EBS volumes, or the VPC, so nothing bills
   silently.

Both scripts pass extra arguments to Terraform, for example `./scripts/down.sh -auto-approve`.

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

## Roadmap

- [x] VPC, EKS cluster and managed add-ons
- [x] ALB ingress with a shared IngressGroup
- [x] Optional custom domain: ACM TLS and Cloudflare DNS
- [ ] Register a domain and switch on HTTPS
- [x] Terraform checks in GitHub Actions
- [x] One-command up/down scripts with leftover checks
- [ ] Remote state in S3 with locking
- [ ] Jenkins pipelines to build, test and deploy a sample app
- [ ] GitOps continuous delivery
- [ ] Prometheus and Grafana monitoring
