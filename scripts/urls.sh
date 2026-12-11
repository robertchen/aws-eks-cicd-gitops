#!/usr/bin/env bash
# Print the UI URLs on the shared ALB and the first-login passwords.
#
#   ./scripts/urls.sh
set -uo pipefail

TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform" && pwd)"
cd "$TF_DIR" || exit 1
export AWS_PAGER=""

region="$(terraform output -raw region 2>/dev/null || true)"
cluster="$(terraform output -raw cluster_name 2>/dev/null || true)"
host="$(terraform output -raw platform_hostname 2>/dev/null || true)"
if [[ -z "$region" || -z "$cluster" ]]; then
  echo "No cluster in Terraform state. Run ./scripts/up.sh first." >&2
  exit 1
fi

ctx="$(aws eks describe-cluster --region "$region" --name "$cluster" --query cluster.arn --output text 2>/dev/null || true)"
if [[ -z "$ctx" ]] || ! kubectl config get-contexts "$ctx" >/dev/null 2>&1; then
  aws eks update-kubeconfig --region "$region" --name "$cluster" >/dev/null || exit 1
  ctx="$(aws eks describe-cluster --region "$region" --name "$cluster" --query cluster.arn --output text)"
fi
k() { kubectl --context "$ctx" --request-timeout=20s "$@"; }

alb="$(k get ingress -n argocd argocd-server -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
if [[ -n "$host" ]]; then
  base="https://$host"
elif [[ -n "$alb" ]]; then
  base="http://$alb"
else
  echo "The ALB is not ready yet (it takes 2 to 3 minutes after the first Ingress). Run this again shortly."
  exit 0
fi

secret() { # secret <namespace> <name> <key>
  k get secret -n "$1" "$2" -o "jsonpath={.data.$3}" 2>/dev/null | base64 --decode 2>/dev/null
}

echo
echo "Shared ALB: ${alb:-<pending>}"
[[ -n "$host" ]] && echo "Hostname:   $host (Cloudflare, via external-dns)"
echo "Open from:  $(terraform output -json alb_inbound_cidrs 2>/dev/null | tr -d '[]"' ) only"
echo
printf '  %-13s %s\n' \
  "Argo CD"      "$base/argocd        (admin / $(secret argocd argocd-initial-admin-secret password || true))" \
  "Grafana"      "$base/grafana       (admin / $(secret monitoring monitoring-grafana admin-password || true))" \
  "Prometheus"   "$base/prometheus" \
  "Alertmanager" "$base/alertmanager" \
  "Jenkins"      "$base/jenkins" \
  "Nginx demo"   "$base/"
echo
jenkins_pw="$(k exec -n jenkins deploy/jenkins -- cat /var/jenkins_home/secrets/initialAdminPassword 2>/dev/null || true)"
echo "Jenkins unlock password: ${jenkins_pw:-(not available yet, or setup already done)}"
echo "A new ALB name can take a few minutes to resolve in DNS."
