#!/usr/bin/env bash
# Create (or update) the whole stack and point kubectl at the cluster.
#
#   ./scripts/up.sh                 # shows the plan and asks for "yes"
#   ./scripts/up.sh -auto-approve   # no prompt
#
# Extra arguments are passed to `terraform apply`.
set -euo pipefail

TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform" && pwd)"
cd "$TF_DIR"

for cmd in terraform aws kubectl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd is not installed." >&2; exit 1; }
done

echo "==> AWS identity"
aws sts get-caller-identity --output table

if [[ ! -f terraform.tfvars ]]; then
  echo "NOTE: no terraform.tfvars found, using the defaults in variables.tf."
  echo "      Copy terraform.tfvars.example to terraform.tfvars to change them."
fi

echo "==> terraform init"
terraform init -input=false

start=$(date +%s)
echo "==> terraform apply (about 15 to 20 minutes)"
terraform apply "$@"

region="$(terraform output -raw region)"
cluster="$(terraform output -raw cluster_name)"

echo "==> Updating kubeconfig"
aws eks update-kubeconfig --region "$region" --name "$cluster"

echo "==> Nodes"
kubectl get nodes -o wide

echo
echo "Up in $(( ($(date +%s) - start) / 60 )) minutes. The meter is running (see README, Cost)."
echo "Try the demo:  kubectl apply -f k8s/examples/sample-apps.yaml"
echo "Tear down:     ./scripts/down.sh"
