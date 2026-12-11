# Every default marked GUESS is a placeholder to confirm before the first apply.

variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-2" # confirmed by Robert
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
  description = "EC2 instance types for the managed node group."
  type        = list(string)
  default     = ["t3.large"] # GUESS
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
  default     = 50 # GUESS
}

variable "node_min_size" {
  description = "Minimum number of nodes."
  type        = number
  default     = 2 # GUESS
}

variable "node_max_size" {
  description = "Maximum number of nodes."
  type        = number
  default     = 4 # GUESS
}

variable "node_desired_size" {
  description = "Desired number of nodes at creation. Ignored on later applies so an autoscaler can manage it."
  type        = number
  default     = 2 # GUESS
}

variable "lb_controller_chart_version" {
  description = "Helm chart version of the AWS Load Balancer Controller (chart 1.N.x ships controller v2.N.x)."
  type        = string
  default     = "1.16.0" # GUESS: check https://github.com/aws/eks-charts for the newest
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
