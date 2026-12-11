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
    user([User]) -->|HTTPS| cf

    subgraph Cloudflare["Cloudflare (free plan)"]
        cf[DNS zone<br/>app.example.com]
    end

    subgraph AWS["AWS us-east-2"]
        acm[ACM wildcard<br/>certificate]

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

How a request reaches an app: the user resolves `app.example.com` in Cloudflare, which points at
the ALB. The ALB terminates TLS with the ACM certificate and forwards straight to pod IPs.
Developers only write a Kubernetes `Ingress`; the AWS Load Balancer Controller builds the ALB and
external-dns publishes the hostname in Cloudflare. No Envoy or NGINX ingress layer is involved.

## Tech stack

| Area | Tool | Status |
|---|---|---|
| Infrastructure as code | Terraform 1.5.7+, AWS provider 6.x, Helm provider 3.x, Cloudflare provider 5.x | Done |
| Network | Amazon VPC (3 AZs, public and private subnets, NAT) via `terraform-aws-modules/vpc` | Done |
| Kubernetes | Amazon EKS with managed node groups via `terraform-aws-modules/eks` v21 | Done |
| Workload identity | EKS Pod Identity (no IRSA trust policies to maintain) | Done |
| Storage | Amazon EBS CSI driver, encrypted gp3 volumes | Done |
| Ingress | AWS Load Balancer Controller provisioning ALBs | Done |
| TLS | AWS Certificate Manager, DNS-validated through Cloudflare | Done |
| DNS | Cloudflare + external-dns | Done |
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
└── .github/workflows/
    └── terraform-ci.yml     # fmt + validate on pull requests
```

## Quick start

Prerequisites: Terraform 1.5.7 or newer, AWS CLI v2 signed in to the target account, kubectl.

```bash
git clone https://github.com/robertchen/aws-eks-cicd-gitops.git
cd aws-eks-cicd-gitops/terraform

cp terraform.tfvars.example terraform.tfvars   # edit your values
export CLOUDFLARE_API_TOKEN=...                # only if domain_name is set

terraform init
terraform plan -out=eks.tfplan
terraform apply eks.tfplan                     # about 15 to 20 minutes

$(terraform output -raw configure_kubectl)
kubectl get nodes
```

Full setup, the Cloudflare steps, and teardown are in [terraform/README.md](terraform/README.md).

## Design decisions

- **ALB through the AWS Load Balancer Controller instead of an in-cluster proxy.** One less
  component to run and patch, native AWS TLS with ACM, and traffic goes straight to pod IPs.
- **Cloudflare DNS instead of Route 53.** Free hosted zone. ACM validation records and app
  hostnames are written there automatically, by Terraform and external-dns respectively.
- **EKS Pod Identity instead of IRSA.** AWS permissions for the controllers are bound to service
  accounts without managing OIDC trust policies.
- **Private nodes.** Nodes and pods live only in private subnets; only the ALB and NAT gateway
  are public.
- **No secrets in git or state.** The Cloudflare token comes from an environment variable for
  Terraform and from a Kubernetes secret for external-dns. `.gitignore` keeps state, plans and
  `*.tfvars` out of the repository.
- **Community modules, pinned.** `terraform-aws-modules` for the VPC, EKS and Pod Identity,
  pinned to a minor version line.

## Cost

This stack costs money while it runs, even with no traffic: the EKS control plane, two EC2 nodes,
the NAT gateway and EBS volumes are billed by the hour. Run `terraform destroy` when you are done
experimenting. See [terraform/README.md](terraform/README.md#cost) for details.

## Roadmap

- [x] VPC, EKS cluster and managed add-ons
- [x] ALB ingress, ACM TLS and Cloudflare DNS
- [x] Terraform checks in GitHub Actions
- [ ] Remote state in S3 with locking
- [ ] Jenkins pipelines to build, test and deploy a sample app
- [ ] GitOps continuous delivery
- [ ] Prometheus and Grafana monitoring
