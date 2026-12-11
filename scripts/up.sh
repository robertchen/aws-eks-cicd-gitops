#!/usr/bin/env bash
# Create (or update) the whole stack, point kubectl at the cluster, wait for
# Argo CD to sync the apps, then print the URLs.
#
#   ./scripts/up.sh                 # shows the plan and asks for "yes"
#   ./scripts/up.sh -auto-approve   # no prompt
#
# Extra arguments are passed to `terraform apply`.
# Before the first run, push this repo: Argo CD deploys clusters/eks and apps/
# from GitHub, not from your disk.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$ROOT_DIR/terraform"
cd "$TF_DIR"
export AWS_PAGER=""

for cmd in terraform aws kubectl curl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd is not installed." >&2; exit 1; }
done

echo "==> AWS identity"
aws sts get-caller-identity --output table

if [[ ! -f terraform.tfvars ]]; then
  echo "NOTE: no terraform.tfvars found, using the defaults in variables.tf."
  echo "      Copy terraform.tfvars.example to terraform.tfvars to change them."
fi

# The shared ALB only accepts traffic from alb_inbound_cidrs (Prometheus and
# Alertmanager have no login). Unless you set it yourself, use your current
# public IP. Re-running up.sh after your IP changes updates the ALB.
if [[ -n "${TF_VAR_alb_inbound_cidrs:-}" ]] \
   || { [[ -f terraform.tfvars ]] && grep -Eq '^[[:space:]]*alb_inbound_cidrs[[:space:]]*=' terraform.tfvars; }; then
  echo "==> ALB inbound CIDRs: set by you"
else
  my_ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')"
  if [[ ! "$my_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: could not detect your public IP. Set alb_inbound_cidrs in terraform.tfvars." >&2
    exit 1
  fi
  printf '# Written by scripts/up.sh: your public IP when you last ran it.\nalb_inbound_cidrs = ["%s/32"]\n' "$my_ip" > alb-cidrs.auto.tfvars
  echo "==> ALB inbound CIDRs: $my_ip/32 (detected, saved in terraform/alb-cidrs.auto.tfvars)"
fi

echo "==> terraform init"
terraform init -input=false

# Warn if the node type isn't free-tier eligible in THIS account. Eligibility
# depends on when the account was created (see README, Cost).
region="$(echo 'var.region' | terraform console 2>/dev/null | tr -d '"' || true)"
types="$(echo 'join(" ", var.node_instance_types)' | terraform console 2>/dev/null | tr -d '"' || true)"
if [[ -n "$region" && -n "$types" ]]; then
  # shellcheck disable=SC2086,SC2016  # $types is a list on purpose; backticks are JMESPath
  not_free="$(aws ec2 describe-instance-types --region "$region" --instance-types $types \
    --query 'InstanceTypes[?FreeTierEligible==`false`].InstanceType' --output text 2>/dev/null || true)"
  if [[ -n "$not_free" && "$not_free" != "None" ]]; then
    echo "NOTE: not free-tier eligible in this account: $not_free (you pay the normal hourly price)."
  else
    echo "==> Node type(s) $types: free-tier eligible in this account"
  fi
fi

start=$(date +%s)
echo "==> terraform apply (about 20 minutes on a fresh create)"
terraform apply "$@"

region="$(terraform output -raw region)"
cluster="$(terraform output -raw cluster_name)"

echo "==> Updating kubeconfig"
aws eks update-kubeconfig --region "$region" --name "$cluster" >/dev/null
ctx="$(aws eks describe-cluster --region "$region" --name "$cluster" --query cluster.arn --output text)"
k() { kubectl --context "$ctx" "$@"; }

echo "==> Nodes"
k get nodes -o wide

if [[ "$(terraform output -raw gitops_enabled 2>/dev/null)" == "true" ]]; then
  echo "==> Waiting for Argo CD to sync the apps (up to 15 minutes)"
  deadline=$(( $(date +%s) + 900 ))
  while :; do
    status="$(k get applications.argoproj.io -n argocd --no-headers \
      -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status 2>/dev/null || true)"
    total=$(printf '%s\n' "$status" | grep -c . || true)
    ready=$(printf '%s\n' "$status" | grep -c ' Synced *Healthy$' || true)
    if (( total > 1 && ready == total )); then
      echo "    all $total Applications Synced and Healthy"
      break
    fi
    if (( $(date +%s) > deadline )); then
      echo "    still syncing after 15 minutes (normal on a cold start, or check the Argo CD UI):"
      printf '%s\n' "$status" | sed 's/^/      /'
      break
    fi
    echo "    $ready/$total Applications Synced and Healthy..."
    sleep 30
  done
fi

echo
echo "Up in $(( ($(date +%s) - start) / 60 )) minutes. The meter is running (see README, Cost)."
"$ROOT_DIR/scripts/urls.sh" || true
echo
echo "Tear down:  ./scripts/destroy.sh"
