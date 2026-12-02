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

# common.sh — shared helpers for the xKS tool.
# Sourced by xks.sh and by each platform module (lib/<platform>.sh).
# Contains no platform-specific logic.

# --- Behaviour flags (the entrypoint overrides these from CLI flags) ---
: "${DRY_RUN:=0}"       # 1 = print mutating commands instead of running them
: "${ASSUME_YES:=0}"    # 1 = do not prompt for confirmation

# --- Logging (all to stderr so stdout stays machine-usable) ---
if [[ -t 2 ]]; then
  _C_RED=$'\033[31m'; _C_YEL=$'\033[33m'; _C_GRN=$'\033[32m'; _C_BLU=$'\033[34m'; _C_RST=$'\033[0m'
else
  _C_RED=''; _C_YEL=''; _C_GRN=''; _C_BLU=''; _C_RST=''
fi

log_info()  { printf '%s[INFO]%s %s\n' "$_C_BLU" "$_C_RST" "$*" >&2; }
log_ok()    { printf '%s[ OK ]%s %s\n' "$_C_GRN" "$_C_RST" "$*" >&2; }
log_warn()  { printf '%s[WARN]%s %s\n' "$_C_YEL" "$_C_RST" "$*" >&2; }
log_error() { printf '%s[FAIL]%s %s\n' "$_C_RED" "$_C_RST" "$*" >&2; }
die()       { log_error "$*"; exit 1; }

# run <cmd...> — execute a MUTATING command, or just print it under --dry-run.
# Use this for anything that creates/changes/deletes cloud or cluster state.
# Read-only probes (describe/list/get) should be called directly.
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s[DRY ]%s %s\n' "$_C_YEL" "$_C_RST" "$*" >&2
    return 0
  fi
  "$@"
}

# require_cmd <cmd> [install-hint] — returns non-zero (does not exit) if missing,
# so callers can aggregate several missing tools before failing.
require_cmd() {
  local cmd="$1" hint="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    log_error "required command not found: ${cmd}${hint:+  — see ${hint}}"
    return 1
  fi
  return 0
}

# probe <description> <cmd...> — run a read-only capability check, log OK/FAIL,
# and return its status. Used by preflight to exit early on missing permissions.
probe() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    log_ok "$desc"
    return 0
  fi
  log_error "$desc"
  return 1
}

# confirm <prompt> — returns 0 to proceed. Auto-yes when ASSUME_YES=1 or non-interactive.
confirm() {
  local prompt="$1" ans
  if [[ "$ASSUME_YES" == "1" ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    log_warn "non-interactive shell and --yes not given; refusing destructive action"
    return 1
  fi
  read -r -p "$prompt [y/N] " ans
  [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}
