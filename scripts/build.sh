#!/usr/bin/env bash
set -euo pipefail

# Local build reference; use an explicit remote update target in disk.sh.
image=${1:-localhost/tailscale-bootc:dev}
sudo podman build --pull=always --tag "$image" .
sudo podman run --rm --entrypoint /usr/bin/rpm "$image" -q \
  tailscale qemu-guest-agent cloud-init openssh-server
