#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: test-artifact.sh LOCAL_IMAGE DISK}
disk=$(realpath "${2:?Missing VM-tested disk}")
# Never publish a test disk on a scan-tool error, missing report or
# mismatched image. The workflow must also have passed its actual VM test.
[[ -f "$disk" ]]
[[ -s dist/scan-gate-blocked ]]
[[ ! -e dist/scan-gate-passed ]]
blocked_id=$(cat dist/scan-gate-blocked)
candidate_id=$(sudo podman image inspect --format '{{.Id}}' "$image")
[[ -n "$candidate_id" && "$blocked_id" == "$candidate_id" ]]
for report in sbom.cdx.json vulnerabilities.json blocking-vulnerabilities.json accepted-upstream-vulnerabilities.json rpm-update-check.txt rpm-file-owners.tsv rpm-inventory.tsv scan-coverage.txt base-vulnerabilities.json base-sbom.syft.json sbom.syft.json govulncheck-tailscale.txt govulncheck-tailscaled.txt tailscale-build.txt fedora-go-diagnostics.txt; do
  [[ -s "dist/$report" ]]
done
mkdir -p test-artifact
zstd -T0 -8 "$disk" -o test-artifact/TEST-ONLY-tailscale-bootc-x86_64.qcow2.zst
cp dist/{sbom.cdx.json,vulnerabilities.json,blocking-vulnerabilities.json,accepted-upstream-vulnerabilities.json,rpm-update-check.txt,rpm-file-owners.tsv,rpm-inventory.tsv,scan-coverage.txt,base-vulnerabilities.json,base-sbom.syft.json,sbom.syft.json,govulncheck-tailscale.txt,govulncheck-tailscaled.txt,tailscale-build.txt,fedora-go-diagnostics.txt} test-artifact/
cat > test-artifact/NOTICE.txt <<'NOTICE'
TEST ONLY - NOT A RELEASE

This disk passed the CI VM boot and Linux forwarding tests, but the vulnerability
checks reported fixable HIGH/CRITICAL matches outside verified current
Fedora packages or Tailscale Govulncheck findings.
See the included reports and RPM inventory.

Do not deploy as your remote-access gateway or enroll into your real
tailnet. Use only in an isolated test network, with no production
credentials or reachable sensitive networks.

This disk is not signed or promoted to the stable OCI channel. The
configured stable update reference may not exist yet. Wait for a
validated, signed stable release before deploying for real use.
SHA256SUMS detects corruption, not authenticity.
NOTICE
(
  cd test-artifact
  sha256sum TEST-ONLY-tailscale-bootc-x86_64.qcow2.zst NOTICE.txt \
    sbom.cdx.json vulnerabilities.json blocking-vulnerabilities.json accepted-upstream-vulnerabilities.json rpm-update-check.txt rpm-file-owners.tsv rpm-inventory.tsv scan-coverage.txt base-vulnerabilities.json base-sbom.syft.json sbom.syft.json govulncheck-tailscale.txt govulncheck-tailscaled.txt tailscale-build.txt fedora-go-diagnostics.txt > SHA256SUMS
)
