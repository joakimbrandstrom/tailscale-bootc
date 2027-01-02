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
# Check the actual effective OpenSSH policy after Cloud-init has completed.
# Test both the provisioned user and root, including connection Match rules
# applicable to the QEMU user-mode networking/host-forward path.
for ssh_user in ci root; do
  effective_ssh=$(sshd -T -C "user=$ssh_user,host=localhost,addr=10.0.2.2,laddr=10.0.2.15,lport=22" | \
    grep -E '^(authenticationmethods|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|gssapiauthentication|hostbasedauthentication|permitrootlogin) ')
  for setting in 'authenticationmethods publickey' 'pubkeyauthentication yes' \
    'passwordauthentication no' 'kbdinteractiveauthentication no' \
    'gssapiauthentication no' 'hostbasedauthentication no' 'permitrootlogin no'; do
    if ! grep -Fxq "$setting" <<< "$effective_ssh"; then
      echo "Effective SSH policy for $ssh_user is missing: $setting" >&2
      exit 1
    fi
  done
done
bootc status --json | jq -e --arg target "$target" '.. | strings | select(. == $target)' >/dev/null
tailscale version
# Verify the actual local daemon socket without authenticating to a tailnet.
[[ -S /run/tailscale/tailscaled.sock ]]
tailscale status --json | jq -e '(.BackendState == "NeedsLogin") or (.BackendState == "NoState") or (.BackendState == "Stopped")' >/dev/null
# A pristine VM must not have any subnet or default routes configured for
# advertisement. Inspect only the relevant assertion, not the full prefs.
tailscale debug prefs | jq -e 'has("AdvertiseRoutes") and ((.AdvertiseRoutes // []) == [])' >/dev/null

# No tailnet login is performed. Verify the Linux forwarding and NAT
# prerequisites with two isolated networks, not Tailscale's authenticated
# data plane. Use documentation-only addresses and the disposable CI guest.
nat_table_created=false
firewall_active=false
cleanup() {
  if [[ "$nat_table_created" == true ]]; then
    nft delete table inet ts_exit_smoke 2>/dev/null || true
  fi
  if [[ "$firewall_active" == true ]]; then
    firewall-cmd --zone=trusted --remove-interface=ts-l >/dev/null 2>&1 || true
    firewall-cmd --zone=trusted --remove-interface=ts-r >/dev/null 2>&1 || true
  fi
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
ip -6 addr add 2001:db8:10::1/64 dev ts-l nodad
ip -6 addr add 2001:db8:20::1/64 dev ts-r nodad
ip link set ts-l up
ip link set ts-r up
ip -n ts-left addr add 192.0.2.2/30 dev ts-la
ip -n ts-right addr add 198.51.100.2/30 dev ts-ra
ip -n ts-left -6 addr add 2001:db8:10::2/64 dev ts-la nodad
ip -n ts-right -6 addr add 2001:db8:20::2/64 dev ts-ra nodad
ip -n ts-left link set ts-la up
ip -n ts-right link set ts-ra up
ip -n ts-left route add default via 192.0.2.1
ip -n ts-right route add default via 198.51.100.1
ip -n ts-left -6 route add default via 2001:db8:10::1
ip -n ts-right -6 route add default via 2001:db8:20::1

# Allow just these disposable interfaces when firewalld is active. Only
# temporary runtime configuration is changed; cleanup also removes it.
if systemctl is-active --quiet firewalld.service; then
  firewall_active=true
  firewall-cmd --zone=trusted --add-interface=ts-l
  firewall-cmd --zone=trusted --add-interface=ts-r
fi

# First check bidirectional routing without our test NAT rules.
ip netns exec ts-left ping -4 -e 101 -c 3 -W 2 198.51.100.2
ip netns exec ts-left ping -6 -e 101 -c 3 -W 2 2001:db8:20::2

# Simulate a WAN destination that has no route back to the client subnet.
# Any successful new echo flow now requires source NAT for the reply.
ip -n ts-right route del default via 198.51.100.1
ip -n ts-right -6 route del default via 2001:db8:20::1
if ip -n ts-right -4 route get 192.0.2.2 >/dev/null 2>&1 ||
   ip -n ts-right -6 route get 2001:db8:10::2 >/dev/null 2>&1; then
  echo "The synthetic WAN unexpectedly has a route to the client." >&2
  exit 1
fi

# Dedicated temporary table, scoped to the test egress interface and
# synthetic addresses. Never flush the guest firewall or touch its uplink.
if nft list table inet ts_exit_smoke >/dev/null 2>&1; then
  echo "Unexpected existing exit-node test table." >&2
  exit 1
fi
nft -f - <<'NFT'
table inet ts_exit_smoke {
  chain postrouting {
    type nat hook postrouting priority srcnat - 5; policy accept;
    oifname "ts-r" ip saddr 192.0.2.0/30 ip daddr 198.51.100.2 counter masquerade
    oifname "ts-r" ip6 saddr 2001:db8:10::/64 ip6 daddr 2001:db8:20::2 counter masquerade
  }
}
NFT
nat_table_created=true

# Use new ICMP identifiers so no earlier connection-tracking entry is reused.
ip netns exec ts-left ping -4 -e 102 -c 3 -W 2 198.51.100.2
ip netns exec ts-left ping -6 -e 102 -c 3 -W 2 2001:db8:20::2
# NAT chains are consulted for the first packet of each new flow. Require hits
# on both rules, in addition to the successful replies and missing WAN routes.
nft -j list chain inet ts_exit_smoke postrouting | jq -e '
  [.nftables[] | .rule? // empty | .expr[] | .counter? // empty | .packets] |
  length == 2 and all(.[]; . > 0)
' >/dev/null
echo "Guest boot, dual-stack forwarding, NAT and security checks passed."
