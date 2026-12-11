output "region" {
  description = "AWS region the cluster is in."
  value       = var.region
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "Kubernetes API server endpoint."
  value       = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 encoded CA certificate for the cluster."
  value       = module.eks.cluster_certificate_authority_data
}

output "cluster_oidc_issuer_url" {
  description = "OIDC issuer URL, for IRSA if you need it."
  value       = module.eks.cluster_oidc_issuer_url
}

output "vpc_id" {
  description = "ID of the VPC."
  value       = module.vpc.vpc_id
}

output "private_subnet_ids" {
  description = "Private subnet IDs (nodes and pods)."
  value       = module.vpc.private_subnets
}

output "public_subnet_ids" {
  description = "Public subnet IDs (internet-facing load balancers)."
  value       = module.vpc.public_subnets
}

output "configure_kubectl" {
  description = "Run this to add the cluster to your kubeconfig."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "acm_certificate_arn" {
  description = "Wildcard certificate for the ALB. Null when enable_custom_domain is false."
  value       = local.dns_enabled ? aws_acm_certificate_validation.apps[0].certificate_arn : null
}

output "custom_domain_enabled" {
  description = "Whether ACM and external-dns on Cloudflare are active."
  value       = local.dns_enabled
}

output "find_alb_hostname" {
  description = "Prints the shared ALB's public DNS name (ready 2 to 3 minutes after the first Ingress)."
  value       = "kubectl get ingress -n argocd argocd-server -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
}

output "alb_inbound_cidrs" {
  description = "CIDRs allowed to reach the shared ALB."
  value       = var.alb_inbound_cidrs
}

output "platform_hostname" {
  description = "Hostname for the UIs in custom domain mode. Empty without a domain."
  value       = local.platform_host
}

output "gitops_enabled" {
  description = "Whether the Argo CD root Application exists."
  value       = var.enable_gitops
}

output "urls" {
  description = "Run this for the UI URLs and first-login passwords."
  value       = "../scripts/urls.sh"
}
