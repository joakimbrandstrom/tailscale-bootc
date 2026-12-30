#!/usr/bin/env bash
set -euo pipefail

# GitHub-hosted Ubuntu runners have limited image build space. These toolchains
# are preinstalled on the disposable runner and are not used by this project.
if [[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == Linux ]]; then
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc
fi
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  podman skopeo qemu-system-x86 qemu-utils cloud-image-utils zstd
df -h
