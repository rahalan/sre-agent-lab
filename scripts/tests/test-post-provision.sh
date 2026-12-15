#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_DIR=$(mktemp -d)
trap 'rm -f "$TEST_DIR/calls"; rmdir "$TEST_DIR"' EXIT
export CALLS_FILE="$TEST_DIR/calls"

# Exported mocks keep these tests offline, including container builds and updates.
azd() {
  case "$*" in
    "env get-value SRE_AGENT_ENDPOINT") echo "https://agent.example.com" ;;
    "env get-value SRE_AGENT_NAME") echo "test-agent" ;;
    "env get-value AZURE_RESOURCE_GROUP") echo "test-rg" ;;
    "env get-value AZURE_CONTAINER_REGISTRY_NAME") echo "testacr" ;;
    "env get-value AZURE_CONTAINER_REGISTRY_ENDPOINT")
      printf '%s' "$TEST_ENDPOINT"
      return "$TEST_ENDPOINT_STATUS"
      ;;
    "env get-value CONTAINER_APP_NAME") echo "test-api" ;;
    "env get-value FRONTEND_APP_NAME") echo "test-frontend" ;;
    "env get-value GITHUB_USER") return 1 ;;
    "env get-value "*) echo "" ;;
    "env set "*) ;;
    *) echo "Unexpected azd call: $*" >&2; return 1 ;;
  esac
}

az() {
  printf '%s\n' "$*" >> "$CALLS_FILE"
  case "$*" in
    "acr show --name testacr --resource-group test-rg --query loginServer -o tsv")
      printf '%s' "$TEST_LOOKUP"
      if [ "$TEST_LOOKUP_STATUS" -ne 0 ]; then
        echo "Registry lookup denied" >&2
      fi
      return "$TEST_LOOKUP_STATUS"
      ;;
    "acr build "*) ;;
    "containerapp update "*) ;;
    "containerapp show "*) printf 'app.example.com\r\n' ;;
    *) echo "Unexpected az call: $*" >&2; return 1 ;;
  esac
}
export -f azd az

run_case() {
  local name="$1" expected_status="$2" output status=0
  export TEST_ENDPOINT="$3" TEST_ENDPOINT_STATUS="$4"
  export TEST_LOOKUP="$5" TEST_LOOKUP_STATUS="$6"
  : > "$CALLS_FILE"
  output=$(bash "$PROJECT_DIR/scripts/post-provision.sh" --build-only 2>&1) || status=$?
  if [ "$status" -ne "$expected_status" ]; then
    printf 'FAIL: %s (exit %s)\n%s\n' "$name" "$status" "$output" >&2
    exit 1
  fi
  if [ "$expected_status" -eq 0 ]; then
    grep -q -- '--image testacr.azurecr.io/grubify-api:latest' "$CALLS_FILE"
    grep -q -- '--image testacr.azurecr.io/grubify-frontend:latest' "$CALLS_FILE"
    if [ -n "$TEST_ENDPOINT" ] && [ "$TEST_ENDPOINT_STATUS" -eq 0 ]; then
      if grep -q '^acr show ' "$CALLS_FILE"; then
        echo "FAIL: $name made an unnecessary registry lookup" >&2
        exit 1
      fi
    else
      grep -q '^acr show --name testacr --resource-group test-rg ' "$CALLS_FILE"
    fi
  else
    [[ "$output" == *"ERROR:"* ]]
    if grep -Eq '^acr build |^containerapp update ' "$CALLS_FILE"; then
      echo "FAIL: $name built or deployed with an unresolved registry" >&2
      exit 1
    fi
    if [ "$TEST_LOOKUP_STATUS" -ne 0 ]; then
      [[ "$output" == *"Registry lookup denied"* ]]
    fi
  fi
  printf 'PASS: %s\n' "$name"
}

run_case "azd endpoint with Windows line endings" 0 $'testacr.azurecr.io\r\n' 0 "" 1
run_case "missing endpoint uses scoped lookup" 0 "" 1 $'testacr.azurecr.io\r\n' 0
run_case "empty endpoint uses scoped lookup" 0 "" 0 "testacr.azurecr.io" 0
run_case "failed lookup stops before build" 1 "" 1 "" 1
run_case "failed lookup with stdout is not accepted" 1 "" 1 "testacr.azurecr.io" 1
run_case "empty lookup stops before build" 1 "" 1 "" 0
run_case "None lookup stops before build" 1 "" 1 "None" 0
run_case "invalid endpoint stops before build" 1 "https://testacr.azurecr.io" 0 "" 0
