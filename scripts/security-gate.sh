#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: security-gate.sh LOCAL_IMAGE [OUTPUT_DIR]}
output=${2:-dist}
if [[ ! -s "$output/scan-gate-passed" ]]; then
  echo "Vulnerability gate has not passed. Review the scan results; publication is blocked." >&2
  exit 1
fi
image_id=$(sudo podman image inspect --format '{{.Id}}' "$image")
if [[ "$(cat "$output/scan-gate-passed")" != "$image_id" ]]; then
  echo "Scan pass does not match the candidate image; publication is blocked." >&2
  exit 1
fi
echo "Detected-vulnerability gate passed for $image_id (see scan-coverage.txt for limitations)."
