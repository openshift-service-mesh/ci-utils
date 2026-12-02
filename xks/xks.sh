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

# xks.sh — modular deploy/undeploy of managed Kubernetes (xKS) clusters for Istio testing.
# Implements EKS. Other platforms can be added as drop-in modules (see README).
#
# Usage:
#   ./xks.sh <deploy|undeploy> [options]
#
# Options:
#   -p, --platform <eks>           Target platform (default: eks)
#   -c, --cluster  <name>          Cluster name
#   -r, --region   <region>        Cloud region (or set AWS_REGION)
#       --node-type  <type>        Worker instance type (default per platform)
#       --node-count <n>           Worker node count (default: 3)
#       --k8s-version <ver>        (EKS) Kubernetes version (default: latest EKS-supported)
#       --config <file>            Shell config file sourced for defaults (see config/eks.env.example)
#       --skip-lb-controller       (EKS) do not install the AWS Load Balancer Controller
#       --fix-pod-sg-strict        (EKS) auto-apply standard Pod-SG mode if strict is detected
#       --keep-oidc                (EKS) keep the IAM OIDC provider on undeploy (default: delete it)
#   -y, --yes                      Do not prompt for confirmation (required for non-interactive undeploy)
#       --dry-run                  Print mutating commands instead of running them
#   -h, --help                     Show this help
#
# Examples:
#   ./xks.sh deploy   --platform eks --cluster cluster-name --region us-west-1
#   ./xks.sh deploy   --platform eks --config config/eks.env
#   ./xks.sh undeploy --platform eks --cluster cluster-name --region us-west-1 --yes
#   ./xks.sh deploy   --platform eks --cluster cluster-name --region us-west-1 --dry-run

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

SUPPORTED_PLATFORMS=(eks)

usage() {
  cat <<'EOF'
xks.sh — modular deploy/undeploy of managed Kubernetes (xKS) clusters for Istio testing.

Usage:
  ./xks.sh <deploy|undeploy> [options]

Options:
  -p, --platform <eks>           Target platform (default: eks)
  -c, --cluster  <name>          Cluster name
  -r, --region   <region>        Cloud region (or set AWS_REGION)
      --node-type  <type>        Worker instance type (default per platform)
      --node-count <n>           Worker node count (default: 3)
      --k8s-version <ver>        (EKS) Kubernetes version (default: latest EKS-supported)
      --config <file>            Shell config file sourced for defaults (see config/eks.env.example)
      --skip-lb-controller       (EKS) do not install the AWS Load Balancer Controller
      --fix-pod-sg-strict        (EKS) auto-apply standard Pod-SG mode if strict is detected
      --keep-oidc                (EKS) keep the IAM OIDC provider on undeploy (default: delete it)
  -y, --yes                      Do not prompt for confirmation (required for non-interactive undeploy)
      --dry-run                  Print mutating commands instead of running them
  -h, --help                     Show this help

Examples:
  ./xks.sh deploy   --platform eks --cluster cluster-name --region us-west-1
  ./xks.sh deploy   --platform eks --config config/eks.env
  ./xks.sh undeploy --platform eks --cluster cluster-name --region us-west-1 --yes
  ./xks.sh deploy   --platform eks --cluster cluster-name --region us-west-1 --dry-run
EOF
}

# --- Parse CLI: pre-scan for --config so flags override config values ---
CONFIG_FILE=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [[ "${args[$i]}" == "--config" ]]; then
    CONFIG_FILE="${args[$((i + 1))]:-}"
  fi
done
if [[ -n "$CONFIG_FILE" ]]; then
  [[ -f "$CONFIG_FILE" ]] || die "config file not found: $CONFIG_FILE"
  log_info "loading config: $CONFIG_FILE"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

ACTION=""
PLATFORM="${PLATFORM:-eks}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    deploy|undeploy)         ACTION="$1";;
    -p|--platform)           PLATFORM="$2"; shift;;
    -c|--cluster)            export CLUSTER_NAME="$2"; shift;;
    -r|--region)             export REGION="$2"; shift;;
    --node-type)             export NODE_TYPE="$2"; shift;;
    --node-count)            export NODE_COUNT="$2"; shift;;
    --k8s-version)           export EKS_K8S_VERSION="$2"; shift;;
    --config)                shift;;                       # already handled in pre-scan
    --skip-lb-controller)    export EKS_INSTALL_LB_CONTROLLER=0;;
    --fix-pod-sg-strict)     export EKS_FIX_POD_SG_STRICT=1;;
    --keep-oidc)             export EKS_DELETE_OIDC_ON_UNDEPLOY=0;;
    -y|--yes)                export ASSUME_YES=1;;
    --dry-run)               export DRY_RUN=1;;
    -h|--help)               usage; exit 0;;
    *)                       usage; die "unknown argument: $1";;
  esac
  shift
done

trap 'log_error "aborted at ${BASH_SOURCE[0]}:${LINENO} (exit $?)"' ERR

# --- Validate selection ---
[[ -n "$ACTION" ]] || { usage; die "missing action: deploy|undeploy"; }

case " ${SUPPORTED_PLATFORMS[*]} " in
  *" $PLATFORM "*) ;;
  *) die "unsupported platform '$PLATFORM' (supported: ${SUPPORTED_PLATFORMS[*]})";;
esac

MODULE="${SCRIPT_DIR}/lib/${PLATFORM}.sh"
[[ -f "$MODULE" ]] || die "platform '${PLATFORM}' is not implemented (missing lib/${PLATFORM}.sh)"
# shellcheck disable=SC1090
source "$MODULE"

# Every module must provide these three functions.
for fn in "${PLATFORM}_preflight" "${PLATFORM}_deploy" "${PLATFORM}_undeploy"; do
  declare -F "$fn" >/dev/null || die "module lib/${PLATFORM}.sh is missing required function: ${fn}()"
done

[[ "$DRY_RUN" == "1" ]] && log_warn "DRY-RUN: no changes will be made"

# --- Preflight always runs first; it exits early on missing tools/permissions ---
"${PLATFORM}_preflight"

case "$ACTION" in
  deploy)   "${PLATFORM}_deploy";;
  undeploy) "${PLATFORM}_undeploy";;
esac
