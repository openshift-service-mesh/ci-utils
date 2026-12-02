#!/usr/bin/env bash

# Copyright Istio Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# eks.sh — Amazon EKS platform module for the xKS tool.
#
# A platform module implements exactly three public functions consumed by the
# entrypoint, each returning non-zero on failure:
#     <platform>_preflight   — verify tooling, auth, and permissions; no changes.
#     <platform>_deploy      — create the cluster and its prerequisites.
#     <platform>_undeploy    — tear everything down in a safe order.
# To add a platform, create lib/<platform>.sh with the <platform>_* equivalents.
#
# Configuration precedence (low -> high): defaults here < --config file < CLI flags.
# Generic vars (CLUSTER_NAME/REGION/NODE_TYPE/NODE_COUNT) are set by the entrypoint;
# EKS-specific EKS_* vars take precedence if explicitly set.

: "${EKS_CLUSTER_NAME:=${CLUSTER_NAME:-xks-eks}}"
: "${EKS_REGION:=${REGION:-${AWS_REGION:-}}}"
: "${EKS_NODE_TYPE:=${NODE_TYPE:-m5.xlarge}}"       # m5.xlarge+ absorbs sidecar/mesh overhead
: "${EKS_NODE_COUNT:=${NODE_COUNT:-3}}"             # >= 3 nodes recommended
: "${EKS_K8S_VERSION:=}"                            # empty = auto-select the latest EKS-supported version at deploy time; set to e.g. 1.30 to pin
: "${EKS_LB_SA_NAME:=aws-load-balancer-controller}"
: "${EKS_LB_POLICY_NAME:=AWSLoadBalancerControllerIAMPolicy}"

# Feature toggles (overridable via flags/config/env). Value shown is the default.
: "${EKS_INSTALL_LB_CONTROLLER:=1}"                 # 1 = install AWS Load Balancer Controller (default); 0 = skip
: "${EKS_ENABLE_PREFIX_DELEGATION:=1}"              # 1 = enable prefix delegation (default); 0 = leave VPC CNI defaults
: "${EKS_FIX_POD_SG_STRICT:=0}"                     # 0 = warn only (default); 1 = auto-apply standard Pod-SG mode if strict
: "${EKS_DELETE_OIDC_ON_UNDEPLOY:=1}"               # 1 = delete the orphaned IAM OIDC provider on undeploy (default); 0 = keep it

EKS_ACCOUNT_ID=""   # populated by eks_preflight

# -----------------------------------------------------------------------------
# Preflight
# -----------------------------------------------------------------------------
eks_preflight() {
  log_info "EKS preflight — tooling, authentication, and permissions"
  local failed=0

  [[ -n "$EKS_REGION" ]] || die "region not set — pass --region or set AWS_REGION / EKS_REGION"

  # Required CLIs (aggregate so all missing tools are reported at once).
  require_cmd aws    "https://docs.aws.amazon.com/cli/"      || failed=1
  require_cmd eksctl "https://eksctl.io/installation/"       || failed=1
  require_cmd kubectl "https://kubernetes.io/docs/tasks/tools/" || failed=1
  require_cmd helm   "https://helm.sh/docs/intro/install/"   || failed=1
  require_cmd jq     "https://jqlang.github.io/jq/"          || failed=1
  require_cmd curl                                           || failed=1
  [[ "$failed" == "0" ]] || die "install the missing tool(s) above and retry"

  # Authentication — capture account id for later ARNs.
  local ident arn
  if ident=$(aws sts get-caller-identity --output json 2>/dev/null); then
    EKS_ACCOUNT_ID=$(jq -r '.Account' <<<"$ident")
    arn=$(jq -r '.Arn' <<<"$ident")
    log_ok "AWS auth OK (account ${EKS_ACCOUNT_ID}, caller ${arn})"
  else
    die "AWS authentication failed — run 'aws configure' or export credentials"
  fi

  # Permission capability probes (read-only). A failure here means a deploy
  # would fail partway through, so we exit early. These are proxies, not a full
  # IAM simulation: creating a cluster also needs create/delete on the same services.
  probe "eks:ListClusters"                aws eks list-clusters --region "$EKS_REGION"                       || failed=1
  probe "iam:ListPolicies"                aws iam list-policies --scope Local --max-items 1                  || failed=1
  probe "ec2:DescribeVpcs"                aws ec2 describe-vpcs --region "$EKS_REGION" --max-results 5       || failed=1
  probe "ec2:DescribeAvailabilityZones"   aws ec2 describe-availability-zones --region "$EKS_REGION"         || failed=1
  probe "cloudformation:ListStacks"       aws cloudformation list-stacks --region "$EKS_REGION" --max-items 1 || failed=1

  if [[ "$failed" != "0" ]]; then
    die "preflight failed — fix the items above (missing tools or IAM permissions) before continuing"
  fi
  log_ok "EKS preflight passed"
}

# -----------------------------------------------------------------------------
# Deploy
# -----------------------------------------------------------------------------
eks_cluster_exists() {
  eksctl get cluster --name "$EKS_CLUSTER_NAME" --region "$EKS_REGION" >/dev/null 2>&1
}

# eks_resolve_k8s_version — leave an explicitly set EKS_K8S_VERSION untouched so
# users can pin any supported version; when it is empty, auto-select the latest
# EKS-supported Kubernetes version. Read-only, so it runs even under --dry-run
# (so the printed ClusterConfig shows the version that would actually be used).
eks_resolve_k8s_version() {
  if [[ -n "${EKS_K8S_VERSION:-}" ]]; then
    log_info "using pinned Kubernetes version ${EKS_K8S_VERSION}"
    return 0
  fi
  log_info "no Kubernetes version set — querying the latest EKS-supported version"
  local latest
  # describe-cluster-versions lists the versions EKS can create; take the highest.
  latest=$(aws eks describe-cluster-versions --region "$EKS_REGION" \
    --query "clusterVersions[?status=='STANDARD_SUPPORT'].clusterVersion" \
    --output text 2>/dev/null | tr '\t' '\n' | sort -V | tail -n1)
  if [[ -z "$latest" ]]; then
    # Fallback: no status filter (older API shapes) still yields the version list.
    latest=$(aws eks describe-cluster-versions --region "$EKS_REGION" \
      --query 'clusterVersions[].clusterVersion' \
      --output text 2>/dev/null | tr '\t' '\n' | sort -V | tail -n1)
  fi
  [[ -n "$latest" ]] || die "could not auto-resolve the latest EKS Kubernetes version — set EKS_K8S_VERSION (or --k8s-version) explicitly"
  EKS_K8S_VERSION="$latest"
  log_ok "auto-selected latest EKS Kubernetes version ${EKS_K8S_VERSION}"
}

# eks_render_clusterconfig <outfile> — emit the eksctl ClusterConfig. Bakes in
# OIDC + the LB controller's IRSA (wellKnownPolicies) so the only post-create
# step is the Helm install.
eks_render_clusterconfig() {
  local out="$1"
  cat >"$out" <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: ${EKS_CLUSTER_NAME}
  region: ${EKS_REGION}
  version: "${EKS_K8S_VERSION}"
iam:
  withOIDC: true
  serviceAccounts:
    - metadata:
        name: ${EKS_LB_SA_NAME}
        namespace: kube-system
      wellKnownPolicies:
        awsLoadBalancerController: true
managedNodeGroups:
  - name: ng-1
    instanceType: ${EKS_NODE_TYPE}
    desiredCapacity: ${EKS_NODE_COUNT}
    minSize: ${EKS_NODE_COUNT}
    maxSize: $(( EKS_NODE_COUNT * 2 ))
    volumeSize: 50
addons:
  - name: vpc-cni
  - name: coredns
  - name: kube-proxy
EOF
}

eks_deploy() {
  eks_resolve_k8s_version
  local work cfg
  work=$(mktemp -d)
  cfg="${work}/eks-clusterconfig.yaml"
  eks_render_clusterconfig "$cfg"
  log_info "generated eksctl ClusterConfig:"
  sed 's/^/    /' "$cfg" >&2

  if eks_cluster_exists; then
    log_warn "cluster '${EKS_CLUSTER_NAME}' already exists — skipping creation (idempotent)"
  else
    log_info "creating cluster '${EKS_CLUSTER_NAME}' in ${EKS_REGION} (~15-20 min)"
    run eksctl create cluster -f "$cfg"
  fi

  log_info "updating kubeconfig"
  run aws eks update-kubeconfig --name "$EKS_CLUSTER_NAME" --region "$EKS_REGION"

  if [[ "$EKS_ENABLE_PREFIX_DELEGATION" == "1" ]]; then
    log_info "enabling VPC CNI prefix delegation (pod-IP density)"
    run kubectl set env daemonset aws-node -n kube-system ENABLE_PREFIX_DELEGATION=true WARM_PREFIX_TARGET=1
  fi

  if [[ "$EKS_INSTALL_LB_CONTROLLER" == "1" ]]; then
    eks_ensure_lb_irsa
    eks_install_lb_controller
  else
    log_warn "skipping AWS Load Balancer Controller (EKS_INSTALL_LB_CONTROLLER=0) — gateways will get a Classic ELB"
  fi

  eks_handle_pod_sg_strict
  eks_verify
  rm -rf "$work"
  log_ok "EKS deploy complete for '${EKS_CLUSTER_NAME}'"
}

# Ensure the LB controller's IRSA service account exists. With a cluster created
# by this tool it already does (wellKnownPolicies); for a pre-existing cluster we
# create the IAM policy + IRSA service account here.
eks_ensure_lb_irsa() {
  if [[ "$DRY_RUN" != "1" ]] && kubectl -n kube-system get sa "$EKS_LB_SA_NAME" >/dev/null 2>&1; then
    log_ok "IRSA service account '${EKS_LB_SA_NAME}' already present"
    return 0
  fi
  log_info "creating IAM policy + IRSA service account for the LB controller"
  local ver work policy_arn
  ver=$(curl -fsSL https://api.github.com/repos/kubernetes-sigs/aws-load-balancer-controller/releases/latest | jq -r '.tag_name')
  [[ -n "$ver" && "$ver" != "null" ]] || die "could not resolve latest AWS Load Balancer Controller version"
  log_info "using AWS Load Balancer Controller ${ver} (its IAM policy is version-specific)"
  work=$(mktemp -d)
  curl -fsSL -o "${work}/iam_policy.json" \
    "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${ver}/docs/install/iam_policy.json"
  policy_arn="arn:aws:iam::${EKS_ACCOUNT_ID}:policy/${EKS_LB_POLICY_NAME}"
  if aws iam get-policy --policy-arn "$policy_arn" >/dev/null 2>&1; then
    log_ok "IAM policy ${EKS_LB_POLICY_NAME} already exists — reusing"
  else
    run aws iam create-policy --policy-name "$EKS_LB_POLICY_NAME" \
      --policy-document "file://${work}/iam_policy.json"
  fi
  run eksctl create iamserviceaccount --cluster "$EKS_CLUSTER_NAME" --region "$EKS_REGION" \
    --namespace kube-system --name "$EKS_LB_SA_NAME" \
    --attach-policy-arn "$policy_arn" --approve
  rm -rf "$work"
}

eks_install_lb_controller() {
  log_info "installing the AWS Load Balancer Controller via Helm"
  run helm repo add eks https://aws.github.io/eks-charts
  run helm repo update eks
  # No --version: the latest chart's appVersion matches the latest controller release
  # whose (version-specific) IAM policy eks_ensure_lb_irsa fetched.
  run helm upgrade --install "$EKS_LB_SA_NAME" eks/aws-load-balancer-controller -n kube-system \
    --set clusterName="$EKS_CLUSTER_NAME" \
    --set serviceAccount.create=false \
    --set serviceAccount.name="$EKS_LB_SA_NAME" \
    --set region="$EKS_REGION"
  run kubectl -n kube-system rollout status deploy/"$EKS_LB_SA_NAME" --timeout=180s
}

# Always-on, read-only check for VPC CNI strict Pod-Security-Group mode.
# This matters only for Istio AMBIENT: in strict mode the VPC CNI misroutes the
# link-local SNAT address (169.254.7.127) that Istio uses to tag kubelet health
# probes, so ambient probes fail. Sidecar is unaffected. It is a known AWS VPC CNI
# limitation. Clusters created by this tool do not enable pod security groups, so
# this normally finds nothing; it is a safeguard for pre-existing clusters.
# The check is harmless and always runs. The *fix* mutates a security setting, so
# it is applied only with --fix-pod-sg-strict (EKS_FIX_POD_SG_STRICT=1).
eks_handle_pod_sg_strict() {
  [[ "$DRY_RUN" == "1" ]] && return 0
  local env_list pod_eni mode
  env_list=$(kubectl set env daemonset aws-node -n kube-system --list 2>/dev/null || true)
  pod_eni=$(awk -F= '/ENABLE_POD_ENI/{print $2}' <<<"$env_list")
  mode=$(awk -F= '/POD_SECURITY_GROUP_ENFORCING_MODE/{print $2}' <<<"$env_list")
  if [[ "$pod_eni" == "true" && "$mode" == "strict" ]]; then
    log_warn "VPC CNI is in strict Pod-SG mode — Istio ambient health probes will fail without the standard-mode fix"
    if [[ "$EKS_FIX_POD_SG_STRICT" == "1" ]]; then
      log_info "applying POD_SECURITY_GROUP_ENFORCING_MODE=standard"
      run kubectl set env daemonset aws-node -n kube-system POD_SECURITY_GROUP_ENFORCING_MODE=standard
      run kubectl -n kube-system rollout restart daemonset aws-node
    else
      log_warn "re-run with --fix-pod-sg-strict to apply the standard-mode fix (changes per-pod SG enforcement)"
    fi
  fi
}

eks_verify() {
  [[ "$DRY_RUN" == "1" ]] && return 0
  log_info "verifying cluster readiness"
  kubectl get nodes -o wide >&2 || log_warn "could not list nodes"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s >&2 || log_warn "not all nodes Ready yet"
  if [[ "$EKS_INSTALL_LB_CONTROLLER" == "1" ]]; then
    kubectl -n kube-system get deploy "$EKS_LB_SA_NAME" >&2 || log_warn "LB controller deployment missing"
  fi
}

# -----------------------------------------------------------------------------
# Undeploy — ordered to avoid orphaned NLBs/security groups
# -----------------------------------------------------------------------------
eks_undeploy() {
  confirm "DELETE EKS cluster '${EKS_CLUSTER_NAME}' in '${EKS_REGION}' and its LB controller / IAM resources?" \
    || die "aborted by user"

  # Capture the OIDC issuer while the cluster still exists (needed for optional cleanup).
  local oidc_issuer=""
  if eks_cluster_exists; then
    oidc_issuer=$(aws eks describe-cluster --name "$EKS_CLUSTER_NAME" --region "$EKS_REGION" \
      --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)

    run aws eks update-kubeconfig --name "$EKS_CLUSTER_NAME" --region "$EKS_REGION" || true

    # 1. Delete LoadBalancer Services FIRST so the still-running controller releases their NLBs.
    eks_delete_loadbalancer_services
    # 2. Only then uninstall the controller.
    run helm -n kube-system uninstall "$EKS_LB_SA_NAME" || log_warn "LB controller was not installed via Helm"
  else
    log_warn "cluster '${EKS_CLUSTER_NAME}' not found — attempting IAM/OIDC cleanup only"
  fi

  # 3. Delete the IRSA service account (removes its IAM role + CloudFormation stack;
  #    for wellKnownPolicies the managed policy is part of that stack).
  run eksctl delete iamserviceaccount --cluster "$EKS_CLUSTER_NAME" --region "$EKS_REGION" \
    --namespace kube-system --name "$EKS_LB_SA_NAME" || log_warn "iamserviceaccount cleanup skipped"

  # 4. Delete the cluster (node groups, control plane, eksctl-created VPC/subnets).
  if eks_cluster_exists; then
    run eksctl delete cluster --name "$EKS_CLUSTER_NAME" --region "$EKS_REGION" --wait
  fi

  # 5. Delete the orphaned IAM OIDC provider by default (eksctl does NOT remove it;
  #    each cluster's issuer is unique, so it is useless once the cluster is gone).
  #    Skipped with --keep-oidc (EKS_DELETE_OIDC_ON_UNDEPLOY=0).
  if [[ "$EKS_DELETE_OIDC_ON_UNDEPLOY" == "1" && -n "$oidc_issuer" && "$oidc_issuer" != "None" ]]; then
    local oidc_id arn
    oidc_id=${oidc_issuer#https://}
    arn="arn:aws:iam::${EKS_ACCOUNT_ID}:oidc-provider/${oidc_id}"
    log_info "deleting IAM OIDC provider ${arn}"
    run aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$arn" \
      || log_warn "OIDC provider deletion failed (may already be gone)"
  fi

  eks_verify_teardown
  log_ok "EKS undeploy complete for '${EKS_CLUSTER_NAME}'"
}

eks_delete_loadbalancer_services() {
  [[ "$DRY_RUN" == "1" ]] && { log_info "[dry-run] would delete all type=LoadBalancer services"; return 0; }
  local svcs
  svcs=$(kubectl get svc -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    2>/dev/null || true)
  if [[ -z "${svcs//[[:space:]]/}" ]]; then
    log_ok "no LoadBalancer services to delete"
    return 0
  fi
  log_info "deleting LoadBalancer services (releases their NLBs) before cluster teardown:"
  printf '%s\n' "$svcs" | sed 's/^/    /' >&2
  while read -r ns name; do
    [[ -z "$ns" ]] && continue
    run kubectl -n "$ns" delete svc "$name" --wait=true
  done <<<"$svcs"
  log_info "waiting ~30s for load balancers to be released..."
  sleep 30
}

eks_verify_teardown() {
  [[ "$DRY_RUN" == "1" ]] && return 0
  log_info "checking for orphaned AWS resources"
  local lbs stacks
  lbs=$(aws elbv2 describe-load-balancers --region "$EKS_REGION" \
    --query "LoadBalancers[?contains(LoadBalancerName, 'k8s-')].LoadBalancerName" --output text 2>/dev/null || true)
  if [[ -n "${lbs//[[:space:]]/}" ]]; then
    log_warn "possible orphaned load balancers (check EC2 console): ${lbs}"
  else
    log_ok "no k8s-* load balancers remain"
  fi
  stacks=$(aws cloudformation list-stacks --region "$EKS_REGION" \
    --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
    --query "StackSummaries[?contains(StackName, '${EKS_CLUSTER_NAME}')].StackName" --output text 2>/dev/null || true)
  if [[ -n "${stacks//[[:space:]]/}" ]]; then
    log_warn "remaining CloudFormation stacks: ${stacks}"
  else
    log_ok "no '${EKS_CLUSTER_NAME}' CloudFormation stacks remain"
  fi
}
