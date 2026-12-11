# DNS on Cloudflare (free plan) instead of Route 53.
# Everything here is skipped unless var.enable_custom_domain is true. With it off,
# no domain and no Cloudflare token are needed: apps are served over HTTP on the
# ALB's own *.elb.amazonaws.com name.

locals {
  dns_enabled = var.enable_custom_domain
}

# Wildcard ACM certificate for the ALB, validated with CNAME records in Cloudflare.
resource "aws_acm_certificate" "apps" {
  count = local.dns_enabled ? 1 : 0

  domain_name               = var.domain_name
  subject_alternative_names = ["*.${var.domain_name}"]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = var.domain_name != "" && var.cloudflare_zone_id != ""
      error_message = "enable_custom_domain = true needs domain_name and cloudflare_zone_id to be set."
    }
  }
}

# The apex and the wildcard share one validation record, so de-duplicate.
locals {
  acm_validation_records = local.dns_enabled ? {
    for o in aws_acm_certificate.apps[0].domain_validation_options : o.resource_record_name => {
      type  = o.resource_record_type
      value = o.resource_record_value
    }...
  } : {}
}

resource "cloudflare_dns_record" "acm_validation" {
  for_each = local.acm_validation_records

  zone_id = var.cloudflare_zone_id
  name    = trimsuffix(each.key, ".")
  type    = each.value[0].type
  content = trimsuffix(each.value[0].value, ".")
  ttl     = 60
  proxied = false # validation records must never be proxied
}

resource "aws_acm_certificate_validation" "apps" {
  count = local.dns_enabled ? 1 : 0

  certificate_arn         = aws_acm_certificate.apps[0].arn
  validation_record_fqdns = [for r in cloudflare_dns_record.acm_validation : r.name]
}

# external-dns watches Ingress hosts (and the external-dns hostname annotation on
# the Argo CD Ingress) and writes CNAMEs to the ALB in Cloudflare. txtOwnerId makes
# it touch only records it created itself.
# It reads its API token from a Kubernetes secret you create by hand (see README),
# so the token never lands in Terraform state or in git.
resource "helm_release" "external_dns" {
  count = local.dns_enabled ? 1 : 0

  name       = "external-dns"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/external-dns/"
  chart      = "external-dns"
  version    = var.external_dns_chart_version

  values = [yamlencode({
    provider      = { name = "cloudflare" }
    sources       = ["ingress"]
    domainFilters = [var.domain_name]
    policy        = "sync" # also deletes records when an Ingress goes (destroy.sh relies on it)
    txtOwnerId    = var.cluster_name
    extraArgs = concat(
      ["--zone-id-filter=${var.cloudflare_zone_id}"],
      var.cloudflare_proxied ? ["--cloudflare-proxied"] : []
    )
    env = [{
      name = "CF_API_TOKEN"
      valueFrom = {
        secretKeyRef = {
          name = "cloudflare-api-token"
          key  = "apiToken"
        }
      }
    }]
  })]

  depends_on = [module.eks]
}
