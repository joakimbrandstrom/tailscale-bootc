#!/usr/bin/env bash
set -euo pipefail
# Cloud-init 23.4+ returns 2 for recoverable warnings, even after provisioning
# finishes. Accept only the observed Fedora hostname warning if the supplied
# NoCloud hostname was actually applied. No other warning/error is ignored.
# The same predicate is exercised by local fixtures before CI builds.
validate_cloud_init_status() {
  local rc=${1:?Missing Cloud-init status exit code}
  local expected=${2:?Missing expected hostname}
  local actual=${3:?Missing actual hostname}
  if [[ "$actual" != "$expected" ]]; then
    echo "Expected guest hostname '$expected', got '$actual'." >&2
    return 1
  fi
  jq -es --arg rc "$rc" --arg warning "Failed to set the hostname to $expected ($expected)" '
    length == 1 and (.[0] |
      .status == "done" and
      .errors == [] and
      (.detail | type == "string" and startswith("DataSourceNoCloud")) and
      (.recoverable_errors | type == "object") and
      (if $rc == "0" then
         .extended_status == "done" and
         (.recoverable_errors | all(.[]; . == []))
       elif $rc == "2" then
         .extended_status == "degraded done" and
         (.recoverable_errors.WARNING | type == "array" and length > 0 and all(.[]; . == $warning)) and
         (.recoverable_errors | to_entries | all(.[]; .key == "WARNING" or .value == []))
       else false end)
    )' >/dev/null
}

if [[ "${1:-}" == --validate-cloud-init-status ]]; then
  shift
  validate_cloud_init_status "$@"
  exit
fi

# Print each check so the failing assertion is visible in CI.
set -x
target=${1:?Expected bootc image reference}
expected_hostname=${2:?Expected NoCloud hostname}
[[ "$(getenforce)" == Enforcing ]]
[[ "$(sysctl -n net.ipv4.ip_forward)" == 1 ]]
[[ "$(sysctl -n net.ipv6.conf.all.forwarding)" == 1 ]]
systemctl is-active --quiet tailscaled.service
systemctl is-active --quiet qemu-guest-agent.service
systemctl is-active --quiet sshd.service
cloud_init_rc=0
cloud_init_wait_rc=0
# Keep the structured status available even when the command exits nonzero.
# Log the status fields rather than arbitrary Cloud-init config/user data.
set +x
# Separate waiting from JSON output so progress messages cannot corrupt it.
cloud-init status --wait >/dev/null || cloud_init_wait_rc=$?
cloud_init_status=$(cloud-init status --format json) || cloud_init_rc=$?
[[ "$cloud_init_wait_rc" -eq "$cloud_init_rc" ]]
printf '%s\n' "$cloud_init_status" | jq '{status,extended_status,detail,errors,recoverable_errors}'
actual_hostname=$(cat /proc/sys/kernel/hostname)
if ! validate_cloud_init_status "$cloud_init_rc" "$expected_hostname" "$actual_hostname" <<< "$cloud_init_status"; then
  echo "Cloud-init provisioning validation failed (exit $cloud_init_rc, hostname $actual_hostname)." >&2
  exit 1
fi
if [[ "$cloud_init_rc" == 2 ]]; then
  echo "Accepted only the known recoverable hostname warning; effective hostname verified: $actual_hostname."
fi
set -x
bootc status --json | jq -e --arg target "$target" '.. | strings | select(. == $target)' >/dev/null
tailscale version
# Verify the actual local daemon socket without authenticating to a tailnet.
[[ -S /run/tailscale/tailscaled.sock ]]
tailscale status --json | jq -e '(.BackendState == "NeedsLogin") or (.BackendState == "NoState") or (.BackendState == "Stopped")' >/dev/null
# No tailnet login is performed in this test, so no route is advertised.
# This verifies forwarding across two isolated test networks using the
# guest's actual routing stack, not Tailscale's authenticated data plane.
cleanup() {
  ip netns del ts-left 2>/dev/null || true
  ip netns del ts-right 2>/dev/null || true
  ip link del ts-l 2>/dev/null || true
  ip link del ts-r 2>/dev/null || true
}
trap cleanup EXIT
ip netns add ts-left
ip netns add ts-right
ip link add ts-l type veth peer name ts-la
ip link add ts-r type veth peer name ts-ra
ip link set ts-la netns ts-left
ip link set ts-ra netns ts-right
ip addr add 192.0.2.1/30 dev ts-l
ip addr add 198.51.100.1/30 dev ts-r
ip link set ts-l up
ip link set ts-r up
ip -n ts-left addr add 192.0.2.2/30 dev ts-la
ip -n ts-right addr add 198.51.100.2/30 dev ts-ra
ip -n ts-left link set ts-la up
ip -n ts-right link set ts-ra up
ip -n ts-left route add default via 192.0.2.1
ip -n ts-right route add default via 198.51.100.1
# If the upstream host firewall is active, allow just these disposable
# interfaces, in runtime configuration only. Their removal cleans up the links.
if systemctl is-active --quiet firewalld.service; then
  firewall-cmd --zone=trusted --add-interface=ts-l
  firewall-cmd --zone=trusted --add-interface=ts-r
fi
ip netns exec ts-left ping -c 3 -W 2 198.51.100.2
echo "Guest boot, forwarding and security checks passed."
