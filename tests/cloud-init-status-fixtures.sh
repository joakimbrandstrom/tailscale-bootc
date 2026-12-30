#!/usr/bin/env bash
set -euo pipefail

check() {
  printf '%s\n' "$1" | bash tests/guest-smoke.sh --validate-cloud-init-status "$2" smoke-test "$3"
}
expect_reject() {
  if check "$@"; then
    echo "Cloud-init validation unexpectedly accepted an invalid fixture." >&2
    exit 1
  fi
}

clean='{"status":"done","extended_status":"done","detail":"DataSourceNoCloud [seed=/dev/vdb]","errors":[],"recoverable_errors":{}}'
warning='{"status":"done","extended_status":"degraded done","detail":"DataSourceNoCloud [seed=/dev/vdb]","errors":[],"recoverable_errors":{"WARNING":["Failed to set the hostname to smoke-test (smoke-test)","Failed to set the hostname to smoke-test (smoke-test)"]}}'
check "$clean" 0 smoke-test
check "$warning" 2 smoke-test
expect_reject "$warning" 2 localhost
expect_reject "$warning" 1 smoke-test
expect_reject "$warning" 0 smoke-test
expect_reject "$clean" 2 smoke-test
expect_reject "$(jq '.errors = ["critical provisioning error"]' <<< "$warning")" 2 smoke-test
expect_reject "$(jq '.recoverable_errors.WARNING += ["other warning"]' <<< "$warning")" 2 smoke-test
expect_reject "$(jq '.recoverable_errors.ERROR = ["user configuration failed"]' <<< "$warning")" 2 smoke-test
expect_reject "$(jq '.detail = "DataSourceNone"' <<< "$warning")" 2 smoke-test
expect_reject "$(jq '.status = "running"' <<< "$warning")" 2 smoke-test
expect_reject "$(jq 'del(.recoverable_errors)' <<< "$clean")" 0 smoke-test
expect_reject 'invalid JSON' 2 smoke-test
echo "Cloud-init status fixtures passed (13 cases)."
