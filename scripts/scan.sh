#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: scan.sh LOCAL_IMAGE [OUTPUT_DIR]}
output=${2:-dist}
# Versioned upstream scanner; Renovate can propose version changes.
trivy_image=${TRIVY_IMAGE:-ghcr.io/aquasecurity/trivy:0.77.0}
mkdir -p "$output"
output=$(realpath "$output")
# Never allow a previous scan pass to authorize a new build.
rm -f "$output/scan-gate-passed" "$output/scan-gate-blocked"
image_id=$(sudo podman image inspect --format '{{.Id}}' "$image")

# CentOS Stream is not covered by Trivy's distro-specific vulnerability
# database. Retain the actual RPM inventory for independent advisory review.
sudo podman run --rm --entrypoint /usr/bin/rpm "$image" -qa \
  --qf '%{NAME}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$output/rpm-inventory.tsv"
{
  sudo podman run --rm --entrypoint /usr/bin/cat "$image" /etc/os-release
  printf '\nTrivy does not support CentOS Stream OS vulnerability matching.\n'
  printf 'The reports detect supported application dependencies and binaries; the RPM inventory is not an OS vulnerability assessment.\n'
  printf 'Coverage documentation: https://trivy.dev/docs/latest/guide/coverage/os/\n'
} > "$output/scan-coverage.txt"
cat "$output/scan-coverage.txt"
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  echo "::warning::Trivy does not cover CentOS Stream OS vulnerabilities. See scan-coverage.txt and rpm-inventory.tsv."
fi

scratch=$(mktemp -d)
trap 'sudo rm -rf "$scratch"; sudo chown -R "$(id -u):$(id -g)" "$output"' EXIT
mkdir -p "$scratch/cache"
sudo podman save --format docker-archive --output "$scratch/image.tar" "$image"
sudo chown "$(id -u):$(id -g)" "$scratch/image.tar"

run_trivy() {
  sudo podman run --rm \
    -v "$scratch:/scan:ro" -v "$scratch/cache:/cache" -v "$output:/results" \
    "$trivy_image" --cache-dir /cache image --input /scan/image.tar "$@"
}
run_trivy --scanners vuln --format json --output /results/vulnerabilities.json
run_trivy --format cyclonedx --output /results/sbom.cdx.json
# No blanket suppressions: retain all findings in the full report, and
# produce a separate machine-readable report filtered by the release policy.
# Exit 23 explicitly differentiates vulnerability findings from scanner errors.
status=0
run_trivy --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed \
  --format json --output /results/blocking-vulnerabilities.json --exit-code 23 || status=$?
sudo chown -R "$(id -u):$(id -g)" "$output"
if [[ "$status" == 23 || "$status" == 0 ]]; then
  python3 - "$output/blocking-vulnerabilities.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as f:
    report = json.load(f)
count = 0
for result in report.get("Results", []):
    findings = result.get("Vulnerabilities") or []
    if not findings:
        continue
    count += len(findings)
    print(f"{result.get('Target', '?')}: {len(findings)} blocking findings")
    for v in findings:
        print(f"  {v.get('VulnerabilityID')} {v.get('Severity')} {v.get('PkgName')} {v.get('InstalledVersion')} -> {v.get('FixedVersion')}")
print(f"Total blocking findings: {count} (may include the same CVE in multiple binaries)")
PY
fi
if [[ "$status" == 23 ]]; then
  # Only an actual completed scan with findings authorizes a test-only artifact.
  printf '%s\n' "$image_id" > "$output/scan-gate-blocked"
  echo "Release blocked by fixable HIGH/CRITICAL dependency findings; no stable image will be published." >&2
  exit "$status"
elif [[ "$status" != 0 ]]; then
  echo "Trivy scanner failed (exit $status); no stable image will be published." >&2
  exit "$status"
fi
# The pass marker is tied to the exact local image, not its mutable tag.
# This is a gate for detected findings, not a certificate of OS coverage.
printf '%s\n' "$image_id" > "$output/scan-gate-passed"
