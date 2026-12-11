#!/usr/bin/env bash
# Tear the whole stack down without leaving billable resources behind.
#
#   ./scripts/down.sh                 # asks before terraform destroy
#   ./scripts/down.sh -auto-approve   # no prompt
#
# Load balancers and EBS volumes created *by Kubernetes* (Ingress, Service type
# LoadBalancer, PVCs) are not in Terraform state. If the cluster is destroyed
# first they are orphaned, keep billing, and can block VPC deletion. So this
# script removes them through Kubernetes while the controllers still run, then
# runs terraform destroy, then reports anything left over.
#
# Extra arguments are passed to `terraform destroy`.
set -uo pipefail

TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform" && pwd)"
cd "$TF_DIR" || exit 1

WAIT_SECONDS=${WAIT_SECONDS:-600}
SYSTEM_NAMESPACES="kube-system kube-public kube-node-lease default"

region="$(terraform output -raw region 2>/dev/null || true)"
cluster="$(terraform output -raw cluster_name 2>/dev/null || true)"
if [[ -z "$region" || -z "$cluster" ]]; then
  echo "No cluster in Terraform state. Running terraform destroy for anything left."
  terraform destroy "$@"
  exit $?
fi
export AWS_REGION="$region"

echo "==> Cluster $cluster in $region"
cluster_up=false
if aws eks describe-cluster --name "$cluster" >/dev/null 2>&1 \
   && aws eks update-kubeconfig --region "$region" --name "$cluster" >/dev/null \
   && kubectl get ns >/dev/null 2>&1; then
  cluster_up=true
else
  echo "WARNING: cannot reach the cluster, skipping the Kubernetes cleanup."
fi

# Count load balancers and target groups the AWS Load Balancer Controller made for this cluster.
# shellcheck disable=SC2329  # called through wait_for
controller_lb_count() {
  aws resourcegroupstaggingapi get-resources \
    --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$cluster" \
    --resource-type-filters elasticloadbalancing:loadbalancer elasticloadbalancing:targetgroup \
    --query 'length(ResourceTagMappingList)' --output text 2>/dev/null || echo "?"
}

wait_for() { # wait_for <description> <command that prints a count>
  local what=$1; shift
  local deadline=$(( $(date +%s) + WAIT_SECONDS ))
  while :; do
    local n; n=$("$@")
    [[ "$n" == "0" ]] && { echo "    $what: none left"; return 0; }
    if (( $(date +%s) > deadline )); then
      echo "WARNING: $what still present after ${WAIT_SECONDS}s ($n)."; return 1
    fi
    echo "    waiting for $what ($n left)..."; sleep 15
  done
}

if $cluster_up; then
  echo "==> 1/4 Deleting Ingresses and LoadBalancer Services"
  kubectl delete ingress --all --all-namespaces --wait=false
  kubectl get svc --all-namespaces -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    | while read -r ns name; do [[ -n "$name" ]] && kubectl delete svc -n "$ns" "$name" --wait=false; done
  wait_for "controller-made ALBs/NLBs and target groups" controller_lb_count

  echo "==> 2/4 Deleting app namespaces and PersistentVolumeClaims (frees EBS volumes)"
  for ns in $(kubectl get ns -o jsonpath='{.items[*].metadata.name}'); do
    [[ " $SYSTEM_NAMESPACES " == *" $ns "* ]] || kubectl delete ns "$ns" --wait=false
  done
  kubectl delete pvc --all --all-namespaces --wait=false
  wait_for "PersistentVolumes" bash -c 'kubectl get pv --no-headers 2>/dev/null | wc -l | tr -d " "'
else
  echo "==> 1/4 and 2/4 skipped (cluster not reachable)"
fi

echo "==> 3/4 terraform destroy"
terraform destroy "$@"
rc=$?

echo "==> 4/4 Checking for leftovers in $region"
lbs=$(aws resourcegroupstaggingapi get-resources \
  --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$cluster" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null)
vols=$(aws ec2 describe-volumes \
  --filters "Name=tag-key,Values=kubernetes.io/created-for/pvc/name" \
  --query 'Volumes[].[VolumeId,Size,State]' --output text 2>/dev/null)
vpcs=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$cluster" \
  --query 'Vpcs[].VpcId' --output text 2>/dev/null)

clean=true
[[ -n "$lbs"  ]] && { clean=false; echo "Load balancers / target groups left:"; echo "$lbs" | tr '\t' '\n'; }
[[ -n "$vols" ]] && { clean=false; echo "EBS volumes made by Kubernetes left (delete with aws ec2 delete-volume):"; echo "$vols"; }
[[ -n "$vpcs" ]] && { clean=false; echo "VPC still exists: $vpcs"; }
$clean && echo "No leftover load balancers, Kubernetes EBS volumes or VPC found."

exit $rc
