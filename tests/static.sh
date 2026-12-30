#!/usr/bin/env bash
set -euo pipefail
for script in scripts/*.sh tests/*.sh; do
  bash -n "$script"
done
test -f Containerfile
grep -qx 'net.ipv4.ip_forward = 1' config/90-tailscale-forwarding.conf
grep -qx 'net.ipv6.conf.all.forwarding = 1' config/90-tailscale-forwarding.conf
grep -qx 'PasswordAuthentication no' config/00-appliance.conf
grep -qx 'PermitRootLogin no' config/00-appliance.conf
grep -q 'systemctl mask bootc-fetch-apply-updates.timer' Containerfile
! grep -R -E 'tskey-(auth|api|client)-[a-zA-Z0-9]+' config examples
echo "Static checks passed."
