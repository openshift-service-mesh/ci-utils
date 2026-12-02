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

# Golden-file tests for xks.sh.
#
# Each case under tests/cases/ is a <name>.args file holding the CLI arguments,
# checked against <name>.golden (the expected combined stdout+stderr, normalized,
# followed by a trailing "[exit N]" line). An optional <name>.env file sets
# environment variables for that run (e.g. MOCK_EKSCTL_GET_CLUSTER_RC=0 to make
# the cluster appear to exist).
#
# The tool runs with fake aws/eksctl/kubectl/helm/curl (tests/mocks/mock) on
# PATH, so no AWS account, credentials, or network are used; jq is used for real.
#
#   ./run.sh           # run every case, diff against its golden
#   UPDATE=1 ./run.sh  # (re)generate the goldens from current output
#
# Do not set -e: we want every case to run even if one fails.

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

PASSED=0
FAILED=0

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
XKS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
XKS_SH="$XKS_DIR/xks.sh"
MOCK="$TESTS_DIR/mocks/mock"
CASES_DIR="$TESTS_DIR/cases"
ORIG_PATH="$PATH"
BIN_DIR=""

setup() {
  if ! command -v jq >/dev/null 2>&1; then
    echo -e "${RED}jq is required to run these tests (the mocks emit JSON for it)${NC}" >&2
    exit 1
  fi
  BIN_DIR="$(mktemp -d /tmp/xks-test-bin.XXXXXX)"
  local name
  for name in aws eksctl kubectl helm curl; do
    cp "$MOCK" "$BIN_DIR/$name"
  done
  chmod +x "$BIN_DIR"/*
}

cleanup() {
  [[ -n "$BIN_DIR" ]] && rm -rf "$BIN_DIR"
}

# Strip ANSI colors and collapse mktemp paths so output is machine-independent.
normalize() {
  sed -E 's/\x1b\[[0-9;]*m//g; s#/tmp/tmp\.[A-Za-z0-9]+#<TMP>#g'
}

run_case() {
  local args_file="$1"
  local name golden env_file raw rc got diff_out
  name="$(basename "$args_file" .args)"
  golden="$CASES_DIR/$name.golden"
  env_file="$CASES_DIR/$name.env"

  local -a envv=()
  [[ -f "$env_file" ]] && mapfile -t envv < <(grep -vE '^[[:space:]]*(#|$)' "$env_file")

  # The .args file is intentionally word-split into separate flags.
  # shellcheck disable=SC2046
  raw=$(cd "$XKS_DIR" && PATH="$BIN_DIR:$ORIG_PATH" env "${envv[@]}" "$XKS_SH" $(cat "$args_file") 2>&1)
  rc=$?
  got=$(printf '%s\n[exit %d]\n' "$raw" "$rc" | normalize)

  if [[ -n "${UPDATE:-}" ]]; then
    printf '%s\n' "$got" >"$golden"
    echo -e "${YELLOW}updated${NC} $name"
    return 0
  fi

  if [[ ! -f "$golden" ]]; then
    echo -e "${RED}✗${NC} $name (no golden — run: UPDATE=1 ./run.sh)"
    ((FAILED++))
    return 1
  fi

  diff_out=$(diff -u "$golden" <(printf '%s\n' "$got"))
  if [[ -z "$diff_out" ]]; then
    echo -e "${GREEN}✓${NC} $name"
    ((PASSED++))
  else
    echo -e "${RED}✗${NC} $name"
    printf '%s\n' "$diff_out" | sed 's/^/    /'
    ((FAILED++))
  fi
}

echo -e "${YELLOW}Running xks.sh golden tests...${NC}"
echo ""

trap cleanup EXIT
setup

shopt -s nullglob
for f in "$CASES_DIR"/*.args; do
  run_case "$f"
done

echo ""
if [[ -n "${UPDATE:-}" ]]; then
  echo "Goldens regenerated — review the diff before committing."
  exit 0
fi

echo "================================"
echo -e "Tests: ${GREEN}$PASSED passed${NC}, ${RED}$FAILED failed${NC}"
echo "================================"

if [[ $FAILED -gt 0 ]]; then
  exit 1
fi
