#!/usr/bin/env bash
set -euo pipefail

image=${1:-localhost/tailscale-bootc:dev}
# Keep the exact upstream base for the baseline scan. A moving tag is resolved
# before the build; the final image records the immutable source reference.
base=$(sed -n 's/^ARG BASE_IMAGE=//p' Containerfile)
[[ -n "$base" ]]
sudo podman pull "$base"
digest=$(sudo podman image inspect --format '{{.Digest}}' "$base")
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
base_ref="${base%:*}@$digest"
sudo podman build --pull=always --layers=false --build-arg "BASE_IMAGE=$base_ref" --tag "$image" .
sudo podman run --rm --entrypoint /usr/bin/rpm "$image" -q \
  qemu-guest-agent cloud-init openssh-server grub2-pc grub2-pc-modules grub2-tools
sudo podman run --rm --entrypoint /usr/bin/tailscale "$image" version
sudo podman run --rm --entrypoint /usr/bin/tailscaled "$image" --version
# Fail early if the disk builder cannot discover the required root filesystem.
sudo podman run --rm --entrypoint /usr/bin/bootc "$image" install print-configuration |
  jq -e '(.filesystem.root.type // ."root-fs-type") == "xfs"'
# BIOS support must be present in the candidate before image-builder runs.
sudo podman run --rm --entrypoint /bin/bash "$image" -euxc '
  ls -ld /usr/bin /usr/sbin
  ls -l /usr/bin/grub2-install /usr/sbin/grub2-install /usr/bin/tailscaled /usr/sbin/tailscaled /usr/lib/grub/i386-pc/modinfo.sh
  test /usr/sbin/grub2-install -ef /usr/bin/grub2-install
  test /usr/sbin/tailscaled -ef /usr/bin/tailscaled
  test -x /usr/sbin/grub2-install
  test -f /usr/lib/grub/i386-pc/modinfo.sh
  /usr/sbin/grub2-install --version
  /usr/sbin/tailscaled --version
'
