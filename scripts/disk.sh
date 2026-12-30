#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: disk.sh LOCAL_IMAGE UPDATE_IMAGE [OUTPUT_DIR]}
target=${2:?Set a registry image reference for bootc updates}
output=${3:-output}
builder=${IMAGE_BUILDER_IMAGE:-ghcr.io/osbuild/image-builder-cli:latest}

mkdir -p "$output"
output=$(realpath "$output")
# The builder uses the rootful Podman store containing the local image.
# Unlike the deprecated bootc-image-builder CLI, image-builder supports
# separate source and update target references.
sudo podman run --rm --privileged --pull=newer \
  -v "$output:/output" \
  -v /var/lib/containers/storage:/var/lib/containers/storage \
  "$builder" build qcow2 \
  --bootc-ref "$image" \
  --bootc-target-ref "$target" \
  --output-dir /output
sudo chown -R "$(id -u):$(id -g)" "$output"
find "$output" -type f -name '*.qcow2' -print
