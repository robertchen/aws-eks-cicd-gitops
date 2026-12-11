#!/usr/bin/env bash
# Tear the whole stack down, including everything Argo CD deployed, without
# leaving billable AWS resources behind.
#
#   ./scripts/destroy.sh          # asks you to type the cluster name once
#   ./scripts/destroy.sh -y       # no prompt (also accepts -auto-approve)
#
# Why not just `terraform destroy`?
#   Argo CD's apps create AWS resources that are NOT in Terraform state:
#   Ingress -> ALB, target groups and security groups (AWS Load Balancer Controller)
#   PVC     -> EBS volume (EBS CSI driver)
#   If Terraform removes the controllers or the cluster first, those resources are
#   orphaned, keep billing, and block the VPC from being deleted. And while Argo
#   CD is running, anything you delete by hand is re-created from git.
#
# So the order is:
#   1. Argo CD: stop auto-sync, delete every Application with cascade, so Argo CD
#      itself deletes what it deployed (Ingresses, PVCs, ...).
#   2. Delete any Ingress / LoadBalancer Service left (manual ones, Terraform's
#      Argo CD Ingress), wait until no load balancer is left in the VPC.
#   3. Delete PVCs and app namespaces, wait until the EBS volumes are gone.
#   4. terraform destroy of the cluster and everything on it (-target=module.eks).
#   5. Sweep: delete any load balancer, target group, security group, network
#      interface left in THIS VPC, and EBS volumes tagged for THIS cluster.
#   6. terraform destroy of the rest (VPC, NAT, IAM, ACM, DNS).
#   7. Report anything still there.
#
# Safe to re-run: every step skips what is already gone.
# Environment: WAIT_SECONDS (default 900) caps each wait.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$ROOT_DIR/terraform"
cd "$TF_DIR" || exit 1

WAIT_SECONDS=${WAIT_SECONDS:-900}
KEEP_NAMESPACES="kube-system kube-public kube-node-lease default argocd"
ARGOCD_FINALIZER="resources-finalizer.argocd.argoproj.io"
export AWS_PAGER=""

assume_yes=false
tf_args=()
for a in "$@"; do
  case "$a" in
    -y | --yes | -auto-approve | --auto-approve) assume_yes=true ;;
    *) tf_args+=("$a") ;;
  esac
done

log() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
tf_out() { terraform output -raw "$1" 2>/dev/null || true; }
# Run terraform destroy with any extra user arguments (bash 3.2 safe for an empty array).
tf_destroy() { terraform destroy -auto-approve -input=false "$@" ${tf_args[@]+"${tf_args[@]}"}; }

# wait_for <description> <command that prints a count>
wait_for() {
  local what=$1 n deadline
  shift
  deadline=$(($(date +%s) + WAIT_SECONDS))
  while :; do
    n=$("$@")
    [[ "$n" == "0" ]] && { info "$what: none left"; return 0; }
    if (($(date +%s) > deadline)); then
      warn "$what still present after ${WAIT_SECONDS}s ($n)."
      return 1
    fi
    info "waiting for $what ($n left)..."
    sleep 15
  done
}

for cmd in terraform aws kubectl; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd is not installed." >&2; exit 1; }
done

# ---------------------------------------------------------------------------
# What are we destroying?
# ---------------------------------------------------------------------------
terraform init -input=false >/dev/null || { echo "ERROR: terraform init failed." >&2; exit 1; }
region="$(tf_out region)"
cluster="$(tf_out cluster_name)"
vpc="$(tf_out vpc_id)"
dns_host="$(tf_out platform_hostname)"

if [[ -z "$region" || -z "$cluster" ]]; then
  if [[ -z "$(terraform state list 2>/dev/null)" ]]; then
    echo "Terraform state is empty: nothing to destroy."
    exit 0
  fi
  warn "No cluster outputs in state; running a plain terraform destroy."
  tf_destroy
  exit $?
fi
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region"
account="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
ctx_arn="arn:aws:eks:$region:$account:cluster/$cluster"

echo "This destroys EKS cluster '$cluster' in $region (VPC ${vpc:-unknown}),"
echo "every app Argo CD deployed on it, and their load balancers and EBS volumes."
if ! $assume_yes; then
  printf 'Type the cluster name to continue: '
  read -r answer
  [[ "$answer" == "$cluster" ]] || { echo "Aborted."; exit 1; }
fi
start=$(date +%s)

# Use a private kubeconfig so nothing here can touch another cluster
# (for example a KIND cluster that is your current kubectl context).
kubeconfig_file="$(mktemp)"
export KUBECONFIG="$kubeconfig_file"
trap 'rm -f "$kubeconfig_file"' EXIT
k() { kubectl --request-timeout=30s "$@"; }

cluster_exists=false
cluster_up=false
if aws eks describe-cluster --name "$cluster" >/dev/null 2>&1; then
  cluster_exists=true
  if aws eks update-kubeconfig --name "$cluster" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 \
     && k get --raw /readyz >/dev/null 2>&1; then
    cluster_up=true
  fi
fi
$cluster_up || warn "Cannot reach the Kubernetes API; skipping the in-cluster cleanup (steps 1-3). The sweep in step 5 still runs."

# Counts used by the waits. Everything in this VPC was made by this stack.
# shellcheck disable=SC2329,SC2317  # called indirectly through wait_for
vpc_lb_count() {
  local lbs tgs
  lbs=$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?VpcId=='$vpc'])" --output text 2>/dev/null || echo 0)
  tgs=$(aws elbv2 describe-target-groups --query "length(TargetGroups[?VpcId=='$vpc'])" --output text 2>/dev/null || echo 0)
  echo $((lbs + tgs))
}
# shellcheck disable=SC2329,SC2317
app_count() { k get applications.argoproj.io -A --no-headers 2>/dev/null | grep -c . || true; }
# shellcheck disable=SC2329,SC2317
pv_count() { k get pv --no-headers 2>/dev/null | grep -c . || true; }

if $cluster_up; then
  # -------------------------------------------------------------------------
  log "1/7 Argo CD: stop auto-sync and delete all Applications (cascade)"
  # -------------------------------------------------------------------------
  if k get crd applications.argoproj.io >/dev/null 2>&1; then
    k delete applicationsets.argoproj.io -A --all --wait=false >/dev/null 2>&1 || true
    # Root first: once it stops syncing it can't re-create the children.
    apps="$(k get applications.argoproj.io -A --no-headers \
      -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null | sort -k2,2 \
      | awk '$2=="root-app"{print; next} {rest=rest $0 "\n"} END{printf "%s", rest}')"
    patch='{"spec":{"syncPolicy":null},"metadata":{"finalizers":["'"$ARGOCD_FINALIZER"'"]}}'
    while read -r ns name; do
      [[ -z "$name" ]] && continue
      k patch applications.argoproj.io -n "$ns" "$name" --type merge -p "$patch" >/dev/null \
        && info "auto-sync off, cascade on: $name"
    done <<<"$apps"
    k delete applications.argoproj.io -A --all --wait=false >/dev/null 2>&1 || true
    if ! wait_for "Argo CD Applications" app_count; then
      warn "Argo CD could not finish deleting these Applications:"
      k get applications.argoproj.io -A -o custom-columns=NAME:.metadata.name,MESSAGE:.status.conditions[*].message 2>/dev/null
      warn "Removing their finalizers; the next steps delete the leftovers directly."
      k get applications.argoproj.io -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
        | while read -r ns name; do
          k patch applications.argoproj.io -n "$ns" "$name" --type json \
            -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null 2>&1 || true
        done
    fi
  else
    info "Argo CD is not installed; nothing to do"
  fi

  # -------------------------------------------------------------------------
  log "2/7 Deleting remaining Ingresses and LoadBalancer Services"
  # -------------------------------------------------------------------------
  k get ingress -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
    | while read -r ns name; do
      [[ -n "$name" ]] && k delete ingress -n "$ns" "$name" --wait=false >/dev/null && info "ingress $ns/$name"
    done
  k get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns name; do
      [[ -n "$name" ]] && k delete svc -n "$ns" "$name" --wait=false >/dev/null && info "service $ns/$name"
    done
  if [[ -n "$vpc" ]] && ! wait_for "load balancers and target groups in $vpc" vpc_lb_count; then
    warn "The controller did not remove them all; step 5 deletes them directly."
    # Let the Ingress objects go so namespaces can finish deleting.
    k get ingress -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
      | while read -r ns name; do
        k patch ingress -n "$ns" "$name" --type json -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null 2>&1 || true
      done
  fi
  if [[ -n "$dns_host" ]]; then
    info "giving external-dns 90s to remove $dns_host from Cloudflare..."
    sleep 90
  fi

  # -------------------------------------------------------------------------
  log "3/7 Deleting app namespaces and PersistentVolumeClaims (frees EBS volumes)"
  # -------------------------------------------------------------------------
  for ns in $(k get ns -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    case " $KEEP_NAMESPACES " in
      *" $ns "*) ;;
      *) k delete ns "$ns" --wait=false >/dev/null 2>&1 && info "namespace $ns" ;;
    esac
  done
  k delete pvc -A --all --wait=false >/dev/null 2>&1 || true
  wait_for "PersistentVolumes" pv_count || warn "Step 5 deletes leftover volumes tagged eks-cluster=$cluster."
else
  log "1/7 to 3/7 skipped (cluster not reachable)"
fi

# ---------------------------------------------------------------------------
log "4/7 terraform destroy: cluster, node group, Helm releases (-target=module.eks)"
# ---------------------------------------------------------------------------
if ! $cluster_exists; then
  # The cluster is already gone, so Helm/Kubernetes resources in state can't be
  # refreshed and would make terraform fail. They died with the cluster.
  stale="$(terraform state list 2>/dev/null | grep -E '^(helm_release|kubernetes_)' || true)"
  if [[ -n "$stale" ]]; then
    info "cluster is gone; dropping its in-cluster resources from state:"
    printf '%s\n' "$stale" | sed 's/^/      /'
    printf '%s\n' "$stale" | while read -r addr; do terraform state rm "$addr" >/dev/null; done
  fi
fi
if ! tf_destroy -target=module.eks; then
  warn "terraform destroy of the cluster failed. Fix the error above and run this script again."
  exit 1
fi

# ---------------------------------------------------------------------------
log "5/7 Sweeping resources Kubernetes left in $vpc"
# ---------------------------------------------------------------------------
vpc_name=""
[[ -n "$vpc" ]] && vpc_name="$(aws ec2 describe-vpcs --vpc-ids "$vpc" \
  --query "Vpcs[0].Tags[?Key=='Name'].Value | [0]" --output text 2>/dev/null || true)"
if [[ -n "$vpc" && "$vpc_name" == "$cluster" ]]; then
  for arn in $(aws elbv2 describe-load-balancers --query "LoadBalancers[?VpcId=='$vpc'].LoadBalancerArn" --output text); do
    aws elbv2 delete-load-balancer --load-balancer-arn "$arn" && info "deleted load balancer $arn"
  done
  wait_for "load balancers in $vpc" bash -c \
    "aws elbv2 describe-load-balancers --query \"length(LoadBalancers[?VpcId=='$vpc'])\" --output text || echo 0"
  for arn in $(aws elbv2 describe-target-groups --query "TargetGroups[?VpcId=='$vpc'].TargetGroupArn" --output text); do
    aws elbv2 delete-target-group --target-group-arn "$arn" && info "deleted target group $arn"
  done

  # ALB network interfaces disappear a little after the ALB; detached ENIs left by
  # the VPC CNI can be deleted directly.
  wait_for "load balancer network interfaces" bash -c \
    "aws ec2 describe-network-interfaces --filters Name=vpc-id,Values=$vpc 'Name=description,Values=ELB *' --query 'length(NetworkInterfaces)' --output text || echo 0"
  for eni in $(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$vpc" Name=status,Values=available \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
    aws ec2 delete-network-interface --network-interface-id "$eni" && info "deleted network interface $eni"
  done

  # Security groups made by the controller (ALB and shared backend group).
  # Terraform's own groups were removed in step 4; "default" can't be deleted.
  sgs="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text)"
  for sg in $sgs; do # drop rules first: the groups can reference each other
    rules="$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
      --query 'SecurityGroupRules[?!IsEgress].SecurityGroupRuleId' --output text)"
    # shellcheck disable=SC2086
    [[ -n "$rules" ]] && aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids $rules >/dev/null
  done
  for sg in $sgs; do
    for _ in 1 2 3 4 5 6; do
      aws ec2 delete-security-group --group-id "$sg" 2>/dev/null && { info "deleted security group $sg"; break; }
      sleep 10
    done
  done
else
  info "VPC not found or not named '$cluster'; skipping the VPC sweep"
fi
for vol in $(aws ec2 describe-volumes --filters "Name=tag:eks-cluster,Values=$cluster" Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text 2>/dev/null); do
  aws ec2 delete-volume --volume-id "$vol" && info "deleted EBS volume $vol"
done

# ---------------------------------------------------------------------------
log "6/7 terraform destroy: VPC, NAT gateway, IAM, certificate, DNS"
# ---------------------------------------------------------------------------
tf_destroy
rc=$?

# ---------------------------------------------------------------------------
log "7/7 Checking for leftovers in $region"
# ---------------------------------------------------------------------------
clean=true
report() { # report <title> <value>
  [[ -z "$2" || "$2" == "None" ]] && return 0
  clean=false
  echo "$1:"
  printf '%s\n' "$2" | tr '\t' '\n' | sed 's/^/      /'
}
report "EKS cluster still exists" "$(aws eks describe-cluster --name "$cluster" --query cluster.status --output text 2>/dev/null)"
report "VPC still exists" "$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$cluster" --query 'Vpcs[].VpcId' --output text 2>/dev/null)"
report "Load balancers / target groups tagged for this cluster" "$(aws resourcegroupstaggingapi get-resources \
  --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$cluster" \
  --resource-type-filters elasticloadbalancing:loadbalancer elasticloadbalancing:targetgroup \
  --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null)"
report "EBS volumes of this cluster" "$(aws ec2 describe-volumes --filters "Name=tag:eks-cluster,Values=$cluster" \
  --query 'Volumes[].[VolumeId,Size,State]' --output text 2>/dev/null)"
report "Elastic IPs named after this cluster" "$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=$cluster*" \
  --query 'Addresses[].[PublicIp,AllocationId]' --output text 2>/dev/null)"
report "CloudWatch log group (delete it, or the next create can fail)" "$(aws logs describe-log-groups \
  --log-group-name-prefix "/aws/eks/$cluster/" --query 'logGroups[].logGroupName' --output text 2>/dev/null)"
other="$(aws ec2 describe-volumes --filters Name=tag-key,Values=kubernetes.io/created-for/pvc/name Name=status,Values=available \
  --query 'Volumes[].[VolumeId,Size,CreateTime]' --output text 2>/dev/null)"
if [[ -n "$other" ]]; then
  echo "Unattached Kubernetes-made EBS volumes in this region from another cluster or an older run"
  echo "(not deleted; check them, then: aws ec2 delete-volume --volume-id <id>):"
  printf '%s\n' "$other" | sed 's/^/      /'
fi
$clean && echo "No leftover cluster, VPC, load balancers, EBS volumes, Elastic IPs or log groups found."
[[ -n "$dns_host" ]] && echo "Check Cloudflare: the $dns_host record should be gone (external-dns, policy sync)."

# Remove the cluster from your normal kubeconfig, too.
if [[ $rc -eq 0 && -n "$account" ]]; then
  unset KUBECONFIG
  kubectl config delete-context "$ctx_arn" >/dev/null 2>&1 || true
  kubectl config delete-cluster "$ctx_arn" >/dev/null 2>&1 || true
  kubectl config delete-user "$ctx_arn" >/dev/null 2>&1 || true
fi

echo
echo "Finished in $((($(date +%s) - start) / 60)) minutes (terraform exit code $rc)."
exit $rc
