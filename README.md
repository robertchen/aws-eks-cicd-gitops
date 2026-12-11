# aws-eks-cicd-gitops

[![Terraform CI](https://github.com/robertchen/aws-eks-cicd-gitops/actions/workflows/terraform-ci.yml/badge.svg)](https://github.com/robertchen/aws-eks-cicd-gitops/actions/workflows/terraform-ci.yml)
![Terraform](https://img.shields.io/badge/Terraform-%E2%89%A51.5.7-7B42BC?logo=terraform)
![AWS EKS](https://img.shields.io/badge/AWS-EKS-FF9900?logo=amazoneks)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.36-326CE5?logo=kubernetes)
![Argo CD](https://img.shields.io/badge/Argo%20CD-3.6-EF7B4D?logo=argo)

A production-style Kubernetes platform on AWS, built from scratch with infrastructure as code
and GitOps. It is the AWS version of the [KIND GitOps lab](https://github.com/robertchen/kind-gitops-lab):
the same Argo CD app-of-apps, kube-prometheus-stack and Jenkins, but on Amazon EKS, with one
Application Load Balancer in front instead of Envoy Gateway and port-forwards.

## Architecture

```mermaid
flowchart LR
    user([You, from alb_inbound_cidrs]) -->|"HTTP (default) or HTTPS (custom domain)"| alb
    gh[(GitHub<br/>this repo)]

    subgraph AWS["AWS us-east-2"]
        subgraph VPC["VPC 10.0.0.0/16 (3 AZs)"]
            subgraph Public["Public subnets"]
                alb["ONE shared ALB<br/>/argocd /grafana /prometheus<br/>/alertmanager /jenkins /"]
                nat[NAT gateway]
            end
            subgraph Private["Private subnets"]
                subgraph EKS["EKS cluster, 2 x m7i-flex.large"]
                    lbc[AWS Load Balancer<br/>Controller]
                    argo[Argo CD]
                    mon[kube-prometheus-stack]
                    jen[Jenkins + EBS gp3 PVC]
                    ngx[nginx demo]
                end
            end
        end
    end

    alb -->|target type ip| argo & mon & jen & ngx
    lbc -.->|builds from Ingresses| alb
    argo -->|pulls clusters/eks, apps/| gh
    argo -.->|deploys| mon & jen & ngx
    EKS -->|egress| nat
```

| Layer | Managed by | What |
|---|---|---|
| AWS + cluster floor | **Terraform** (`terraform/`) | VPC, EKS, IAM, EBS CSI, gp3 StorageClass, AWS Load Balancer Controller and its shared-ALB settings, Argo CD, the root Application |
| Everything on the cluster | **Argo CD** (`clusters/eks/`, `apps/`) | kube-prometheus-stack, nginx demo, Jenkins (+ ServiceMonitor and Grafana dashboard) |

Every Ingress just says `ingressClassName: alb`. The `alb` IngressClassParams that Terraform
creates put them all in one IngressGroup, so the cluster pays for **one** ALB, and set the
allowed source IPs and (with a domain) the HTTPS certificate. Nothing cluster-specific is in git.

### Prometheus stack: Terraform or Argo CD?

Argo CD. Terraform installs only what must exist before GitOps can work (the controllers
Argo CD depends on, and Argo CD itself). Everything after that is an Argo CD Application:

- **One way to change the cluster.** Bump the chart version or a value in git, and Argo CD
  rolls it out and shows the diff. With `helm_release` you'd have two deploy tools.
- **CRDs.** kube-prometheus-stack ships large, frequently changing CRDs. Argo CD's server-side
  apply handles them; Terraform's Helm provider doesn't upgrade CRDs at all.
- **Drift.** Argo CD self-heals from git. Terraform only notices drift when you next run plan.
- **Clean teardown.** Because Argo CD owns the apps, deleting its Applications with a cascade
  removes everything they deployed, including the ALB rules and EBS volumes (see below).

The rule of thumb: Terraform for what has to exist *before* the GitOps controller, Argo CD for
what runs *on top* of it.

## Repository layout

```
.
├── terraform/                 # AWS and the cluster floor
│   ├── versions.tf            # Terraform and provider versions, provider config
│   ├── variables.tf           # All inputs, with defaults
│   ├── vpc.tf                 # VPC, subnets, NAT, load balancer subnet tags
│   ├── eks.tf                 # EKS cluster, node group, managed add-ons, EBS CSI role
│   ├── lb-controller.tf       # AWS Load Balancer Controller + shared-ALB IngressClassParams
│   ├── storage.tf             # default gp3 StorageClass (volumes tagged with the cluster)
│   ├── argocd.tf              # Argo CD, its Ingress (/argocd), the root Application
│   ├── dns.tf                 # optional: ACM certificate, Cloudflare, external-dns
│   ├── outputs.tf
│   └── terraform.tfvars.example
├── clusters/eks/              # Argo CD child Applications (app of apps)
│   ├── kustomization.yaml
│   ├── monitoring-app.yaml    # kube-prometheus-stack (Helm chart, pinned)
│   ├── nginx-app.yaml
│   └── jenkins-app.yaml
├── apps/
│   ├── nginx/                 # Deployment, Service, Ingress at /
│   └── jenkins/               # Deployment, PVC, Service, Ingress at /jenkins, ServiceMonitor
├── k8s/examples/
│   └── sample-apps.yaml       # manual (non-GitOps) apps on the same ALB
├── scripts/
│   ├── up.sh                  # apply, kubeconfig, wait for Argo CD, print URLs
│   ├── urls.sh                # URLs and first-login passwords
│   └── destroy.sh             # full, ordered teardown with leftover sweep
└── .github/workflows/
    └── terraform-ci.yml       # fmt, validate, shellcheck, YAML on pull requests
```

## Quick start

Prerequisites: Terraform 1.5.7+, AWS CLI v2 signed in, kubectl, curl. This repository must be
**pushed and public**: Argo CD deploys `clusters/eks` and `apps/` from GitHub, not from your disk.

```bash
git push origin main                            # Argo CD reads from GitHub

cd terraform
cp terraform.tfvars.example terraform.tfvars    # edit your values
../scripts/up.sh                                # about 20 to 25 minutes
```

`up.sh` detects your public IP and allows only that IP on the ALB (saved in
`terraform/alb-cidrs.auto.tfvars`, git-ignored). If your IP changes, run `up.sh` again. At the
end it prints something like:

```
  Argo CD       http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/argocd        (admin / ...)
  Grafana       http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/grafana       (admin / ...)
  Prometheus    http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/prometheus
  Alertmanager  http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/alertmanager
  Jenkins       http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/jenkins
  Nginx demo    http://k8s-platform-0123456789.us-east-2.elb.amazonaws.com/
```

Run `./scripts/urls.sh` any time to print them again. When you're done: `./scripts/destroy.sh`.

Compared with the KIND lab: no SSH tunnels, no port-forwards, no `/etc/hosts` entry. Each app
is a path on the one ALB.

| KIND lab | This repo |
|---|---|
| Envoy Gateway + `HTTPRoute` | AWS Load Balancer Controller + `Ingress` (class `alb`) |
| `kubectl port-forward` + SSH tunnel | Shared internet-facing ALB, limited to your IP |
| `jenkins.local` host routing | Path routing: `/jenkins`, `/grafana`, ... |
| `standard` (local-path) StorageClass | `gp3` EBS StorageClass |
| `02-install-argocd.sh`, `03-bootstrap-gitops.sh` | Terraform `helm_release` (Argo CD + root Application) |

### Adding an app

Add `apps/<name>/` with an Ingress using `ingressClassName: alb` and a unique path, add
`clusters/eks/<name>-app.yaml` (copy `nginx-app.yaml`, keep the `finalizers` entry), list it in
`clusters/eks/kustomization.yaml`, push. The app gets a rule on the existing ALB; no new load
balancer, no Terraform change. Apps under a sub-path must be told about it (Grafana
`serve_from_sub_path`, Prometheus `routePrefix`, Jenkins `--prefix`), because the ALB forwards
the path unchanged.

## Teardown: how destroy.sh removes everything

`terraform destroy` alone is not enough. Argo CD's apps create AWS resources that Terraform
never saw: each Ingress adds rules, target groups and security groups to the ALB, and each
PVC is an EBS volume. Destroy the controllers or the cluster first and those are orphaned,
keep billing, and block the VPC from being deleted. And while Argo CD runs, anything you delete
by hand comes straight back from git.

`./scripts/destroy.sh` (type the cluster name to confirm, or pass `-y`):

1. **Argo CD first.** Turns off auto-sync (root Application first, so it can't re-create its
   children), then deletes every Application. Each one carries the
   `resources-finalizer.argocd.argoproj.io` finalizer, so the delete cascades: Argo CD itself
   deletes what it deployed, including Ingresses and PVCs.
2. **Ingresses and LoadBalancer Services** that are left (Terraform's Argo CD Ingress, anything
   applied by hand), then waits until no load balancer or target group is left in the VPC.
3. **PVCs and app namespaces**, then waits until every PersistentVolume (EBS volume) is gone.
4. **`terraform destroy -target=module.eks`**: cluster, nodes and all Helm releases.
5. **Sweep** anything still in *this* VPC (load balancers, target groups, security groups,
   detached network interfaces) and EBS volumes tagged `eks-cluster=<cluster_name>`. Only
   resources in the VPC Terraform created, or with this cluster's tag, are touched.
6. **`terraform destroy`** of the rest: VPC, NAT gateway, IAM roles, certificate, DNS.
7. **Report** anything left: cluster, VPC, load balancers, EBS volumes, Elastic IPs, log groups.

It uses its own temporary kubeconfig, so it can never delete namespaces on another cluster that
happens to be your current kubectl context. It is safe to re-run: every step skips what is
already gone, and if the cluster is already deleted it skips straight to the sweep.

## Free tier, and what it doesn't cover

AWS changed the Free Tier on 2025-07-15. For accounts created on or after that date, the
free-tier-eligible instance types are t3.micro, t3.small, t4g.micro, t4g.small, c7i-flex.large
and m7i-flex.large, paid from the sign-up credits ($100, plus up to $100 more) for 6 months.
Older accounts only get t2.micro/t3.micro for their first 12 months. `up.sh` checks your
account and tells you if the node type isn't eligible.

The default is **2 x m7i-flex.large** (2 vCPU, 8 GiB, 29 pods each). The smaller types don't
fit this stack: t3.micro allows only 4 pods per node, and t3.small (2 GiB, 11 pods) would need
5 or more nodes for Argo CD, monitoring and Jenkins.

The free tier never covered the EKS control plane, the NAT gateway, the ALB or public IPv4
addresses. Those bill normally, or use up the credits.

## Cost

Rough on-demand prices in `us-east-2`, December 2026. Check the
[EKS](https://aws.amazon.com/eks/pricing/), [EC2](https://aws.amazon.com/ec2/pricing/on-demand/),
[VPC/NAT](https://aws.amazon.com/vpc/pricing/) and [ELB](https://aws.amazon.com/elasticloadbalancing/pricing/)
pricing pages before relying on them.

| Item | Per hour |
|---|---|
| EKS control plane | $0.10 |
| 2 x `m7i-flex.large` nodes (free-tier eligible, see above) | $0.19 |
| NAT gateway (plus $0.045 per GB through it) | $0.045 |
| Public IPv4 address on the NAT gateway | $0.005 |
| 2 x 30 GiB gp3 node disks, 5 GiB Jenkins volume | $0.01 |
| Shared ALB (plus LCUs and its public IPs) | about $0.04 |
| **Total** | **about $0.39** |

About $1.60 for a 4-hour session, but about $285 a month if left running. Create it when you
need it and run `destroy.sh` when you stop. Control plane logging is off by default
(`enable_control_plane_logs`), so there is no CloudWatch Logs charge.

## Custom domain (optional)

Set `enable_custom_domain = true`, `domain_name` and `cloudflare_zone_id`, export
`CLOUDFLARE_API_TOKEN`, run `up.sh`, then create the external-dns secret described in
[terraform/README.md](terraform/README.md). The ACM certificate goes on the shared ALB through
the IngressClassParams, so the listener becomes HTTPS:443, and external-dns points
`platform.<domain>` at the ALB. URLs become `https://platform.<domain>/grafana` and so on. No
manifest in git changes.

## Design decisions

- **One ALB for everything** through an IngressGroup set on the IngressClass, not per-Ingress
  annotations. Adding apps doesn't add load balancers, and git stays cluster-agnostic.
- **ALB limited to your IP.** Prometheus and Alertmanager have no login, so `alb_inbound_cidrs`
  is required and `up.sh` fills it in.
- **Terraform bootstraps, Argo CD deploys.** See "Prometheus stack: Terraform or Argo CD?".
- **Cascading Application finalizers** on every Application, so teardown is "delete the apps,
  wait, then destroy the infrastructure".
- **EKS Pod Identity instead of IRSA** for the controllers' AWS permissions.
- **Private nodes.** Only the ALB and NAT gateway are public.
- **No secrets in git or state.** Argo CD and Grafana generate their admin passwords in the
  cluster; the Cloudflare token comes from an environment variable and a Kubernetes secret.
- **Pinned versions.** Terraform modules, the Load Balancer Controller, Argo CD and
  kube-prometheus-stack chart versions are pinned.

## Roadmap

- [x] VPC, EKS cluster and managed add-ons
- [x] Shared ALB ingress, limited to your IP
- [x] Optional custom domain: ACM TLS and Cloudflare DNS
- [x] Terraform checks in GitHub Actions
- [x] One-command up/destroy scripts with leftover sweep
- [x] GitOps continuous delivery with Argo CD (app of apps)
- [x] Prometheus, Alertmanager and Grafana monitoring
- [x] Jenkins with persistent EBS storage and metrics
- [ ] Jenkins pipelines that build, test and deploy a sample app through Argo CD
- [ ] Remote state in S3 with locking
- [ ] Register a domain and switch on HTTPS
