#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: scan.sh LOCAL_IMAGE [OUTPUT_DIR]}
output=${2:-dist}
# Versioned upstream scanner; Renovate can propose version changes.
trivy_image=${TRIVY_IMAGE:-ghcr.io/aquasecurity/trivy:0.77.0}
mkdir -p "$output"
output=$(realpath "$output")
scratch=$(mktemp -d)
trap 'sudo rm -rf "$scratch"' EXIT
mkdir -p "$scratch/cache"
sudo podman save --format docker-archive --output "$scratch/image.tar" "$image"
sudo chown "$(id -u):$(id -g)" "$scratch/image.tar"
# Generate full vulnerability results + SBOM before applying the gate.
run_trivy() {
  sudo podman run --rm \
    -v "$scratch:/scan:ro" -v "$scratch/cache:/cache" -v "$output:/results" \
    "$trivy_image" --cache-dir /cache image --input /scan/image.tar "$@"
}
run_trivy --scanners vuln --format json --output /results/vulnerabilities.json
run_trivy --format cyclonedx --output /results/sbom.cdx.json
# Gate on HIGH/CRITICAL vulnerabilities that have an available fix.
# Unfixed findings remain visible in the full report; no blanket ignore file.
status=0
run_trivy --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 || status=$?
sudo chown -R "$(id -u):$(id -g)" "$output"
exit "$status"
