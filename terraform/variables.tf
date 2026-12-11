# Every default marked GUESS is a placeholder to confirm before the first apply.

variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-2"
}

variable "cluster_name" {
  description = "Name of the EKS cluster. Also used to name the VPC and IAM roles."
  type        = string
  default     = "demo-eks" # GUESS
}

variable "kubernetes_version" {
  description = "Kubernetes minor version for the control plane and node group."
  type        = string
  default     = "1.36" # GUESS: 1.35-1.37 are in EKS standard support as of Dec 2026
}

variable "vpc_cidr" {
  description = "CIDR block for the new VPC."
  type        = string
  default     = "10.0.0.0/16" # GUESS: must not overlap networks you peer or VPN with
}

variable "az_count" {
  description = "Number of availability zones to spread subnets across."
  type        = number
  default     = 3
}

variable "single_nat_gateway" {
  description = "true = one shared NAT gateway (cheaper, single AZ point of failure). false = one per AZ."
  type        = bool
  default     = true # GUESS: cost-saving default, set false for production
}

variable "endpoint_public_access" {
  description = "Whether the Kubernetes API endpoint is reachable from the internet."
  type        = bool
  default     = true # GUESS
}

variable "endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint. Narrow this to your office or VPN IPs."
  type        = list(string)
  default     = ["0.0.0.0/0"] # GUESS: wide open, restrict before real use
}

variable "node_instance_types" {
  description = "EC2 instance types for the managed node group. Free-tier eligible for AWS accounts created on or after 2025-07-15: t3.micro, t3.small, t4g.micro, t4g.small, c7i-flex.large, m7i-flex.large. Check yours with: aws ec2 describe-instance-types --filters Name=free-tier-eligible,Values=true"
  type        = list(string)
  # m7i-flex.large = 2 vCPU, 8 GiB, up to 29 pods. The smallest free-tier type that
  # fits Argo CD + kube-prometheus-stack + Jenkins on 2 nodes. t3.small (2 GiB,
  # 11 pods) would need 5+ nodes; t3.micro (1 GiB, 4 pods) cannot run this stack.
  default = ["m7i-flex.large"]
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT."
  type        = string
  default     = "ON_DEMAND"
}

variable "node_ami_type" {
  description = "EKS AMI type for the node group."
  type        = string
  default     = "AL2023_x86_64_STANDARD"
}

variable "node_disk_size" {
  description = "Root volume size in GiB for each node."
  type        = number
  default     = 30
}

variable "node_min_size" {
  description = "Minimum number of nodes."
  type        = number
  default     = 1
}

variable "node_max_size" {
  description = "Maximum number of nodes."
  type        = number
  default     = 3
}

variable "node_desired_size" {
  description = "Desired number of nodes at creation. Ignored on later applies so an autoscaler can manage it."
  type        = number
  default     = 2
}

variable "enable_control_plane_logs" {
  description = "Send EKS control plane logs (api, audit, authenticator) to CloudWatch Logs. Off by default in this lab: it costs money and the log group can collide on the next create."
  type        = bool
  default     = false
}

variable "lb_controller_chart_version" {
  description = "Helm chart version of the AWS Load Balancer Controller (eks-charts, stable/aws-load-balancer-controller)."
  type        = string
  default     = "3.7.1" # newest on 2026-12-11
}

variable "alb_group_name" {
  description = "IngressGroup name. Every Ingress with ingressClassName alb joins this group, so the whole cluster shares ONE ALB."
  type        = string
  default     = "platform"
}

variable "alb_inbound_cidrs" {
  description = "CIDRs allowed to reach the shared ALB, e.g. [\"203.0.113.7/32\"]. Prometheus and Alertmanager have no login, so keep this to your own IP. scripts/up.sh fills in your current public IP when this is empty."
  type        = list(string)
  default     = []
}

variable "platform_subdomain" {
  description = "With enable_custom_domain = true, the UIs are served at https://<platform_subdomain>.<domain_name>/argocd, /grafana and so on."
  type        = string
  default     = "platform"
}

# --- Argo CD and GitOps -------------------------------------------------------

variable "argocd_chart_version" {
  description = "Helm chart version of Argo CD (argo-helm, chart argo-cd)."
  type        = string
  default     = "10.20.9" # newest on 2026-12-11 (Argo CD v3.6.6)
}

variable "argocd_apps_chart_version" {
  description = "Helm chart version of argocd-apps, used to create the root Application."
  type        = string
  default     = "2.0.10" # newest on 2026-12-11
}

variable "enable_gitops" {
  description = "Create the Argo CD root Application that syncs gitops_path. false = Argo CD is installed but deploys nothing."
  type        = bool
  default     = true
}

variable "gitops_repo_url" {
  description = "Git repository Argo CD syncs from. Must be public, or add repository credentials to Argo CD."
  type        = string
  default     = "https://github.com/robertchen/aws-eks-cicd-gitops.git"
}

variable "gitops_revision" {
  description = "Branch, tag or commit Argo CD tracks."
  type        = string
  default     = "main"
}

variable "gitops_path" {
  description = "Folder in gitops_repo_url holding the child Application manifests (app of apps)."
  type        = string
  default     = "clusters/eks"
}

variable "enable_custom_domain" {
  description = "true = issue an ACM certificate and run external-dns for domain_name on Cloudflare (HTTPS on your own hostnames). false = no domain needed; apps are reached over HTTP on the ALB's own DNS name."
  type        = bool
  default     = false
}

variable "domain_name" {
  description = "Cloudflare-managed domain for app hostnames, e.g. example.com. Required when enable_custom_domain is true."
  type        = string
  default     = ""
}

variable "cloudflare_zone_id" {
  description = "Cloudflare zone ID of domain_name (Cloudflare dashboard, domain Overview page, right-hand column). Required when enable_custom_domain is true."
  type        = string
  default     = ""
}

variable "cloudflare_proxied" {
  description = "true = traffic goes through Cloudflare's proxy (orange cloud) before the ALB. false = DNS only."
  type        = bool
  default     = false # GUESS: DNS only is simplest; see README before turning on
}

variable "external_dns_chart_version" {
  description = "Helm chart version of external-dns (kubernetes-sigs chart)."
  type        = string
  default     = "1.19.0" # GUESS: check https://github.com/kubernetes-sigs/external-dns/releases
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    Project   = "AWS_EKS" # GUESS
    ManagedBy = "terraform"
  }
}
