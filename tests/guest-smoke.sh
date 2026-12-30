#!/usr/bin/env bash
set -euo pipefail
# Print each check so the failing assertion is visible in CI.
set -x

target=${1:?Expected bootc image reference}
test "$(getenforce)" = Enforcing
test "$(sysctl -n net.ipv4.ip_forward)" = 1
test "$(sysctl -n net.ipv6.conf.all.forwarding)" = 1
systemctl is-active --quiet tailscaled.service
systemctl is-active --quiet qemu-guest-agent.service
systemctl is-active --quiet sshd.service
cloud-init status --wait --long
bootc status --json | jq -e --arg target "$target" '.. | strings | select(. == $target)' >/dev/null
tailscale version
# Verify the actual local daemon socket without authenticating to a tailnet.
test -S /run/tailscale/tailscaled.sock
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
