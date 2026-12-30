#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: scan.sh LOCAL_IMAGE [OUTPUT_DIR]}
output=${2:-dist}
syft_image=${SYFT_IMAGE:-docker.io/anchore/syft:v1.58.0}
grype_image=${GRYPE_IMAGE:-docker.io/anchore/grype:v0.124.0}
go_image=${GO_IMAGE:-docker.io/library/golang:1.27.5}
mkdir -p "$output"
output=$(realpath "$output")
evaluator=$(realpath "$(dirname "${BASH_SOURCE[0]}")/evaluate-scan.py")
# Never allow a previous scan pass or report to authorize a new build.
rm -f "$output"/{scan-gate-passed,scan-gate-blocked,vulnerabilities.json,base-vulnerabilities.json,sbom.cdx.json,sbom.syft.json,base-sbom.syft.json,blocking-vulnerabilities.json,accepted-upstream-vulnerabilities.json,rpm-update-check.txt,rpm-file-owners.tsv,govulncheck-tailscale.txt,govulncheck-tailscaled.txt,scan-coverage.txt,rpm-inventory.tsv,tailscale-build.txt,fedora-go-diagnostics.txt}
image_id=$(sudo podman image inspect --format '{{.Id}}' "$image")
base_ref=$(sudo podman image inspect --format '{{index .Labels "org.opencontainers.image.base.name"}}' "$image")
[[ "$base_ref" =~ ^quay\.io/fedora/fedora-bootc@sha256:[a-f0-9]{64}$ ]]

sudo podman run --rm --entrypoint /usr/bin/rpm "$image" -qa \
  --qf '%{NAME}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\t%{VENDOR}\n' | sort > "$output/rpm-inventory.tsv"
# Validate available vendor package updates on the exact candidate. Check
# official Fedora repositories explicitly; never skip unavailable metadata.
# DNF5 returns 100 for available updates, 0 for none, other codes on errors.
dnf_status=0
sudo podman run --rm --entrypoint /usr/bin/dnf "$image" \
  --repo=fedora --repo=updates --refresh \
  --setopt=fedora.skip_if_unavailable=false --setopt=updates.skip_if_unavailable=false \
  check-upgrade > "$output/rpm-update-check.txt" 2>&1 || dnf_status=$?
printf '\nDNF_EXIT_STATUS=%s\n' "$dnf_status" >> "$output/rpm-update-check.txt"
cat "$output/rpm-update-check.txt"
# Continue to retain the scans even if freshness cannot be established;
# the evaluator fails closed and cannot issue a release marker.
echo "Fedora RPMs associated with the previous inherited findings:"
grep -E '^(podman|podman-remote|skopeo|toolbox|python3-oauthlib)[[:space:]]' "$output/rpm-inventory.tsv" || true
{
  sudo podman run --rm --entrypoint /usr/bin/cat "$image" /etc/os-release
  printf '\nImage ID: %s\nUpstream base: %s\n' "$image_id" "$base_ref"
  printf 'Syft inventories the squashed filesystem; Grype matches Fedora RPMs and application dependencies.\n'
  printf 'Govulncheck scans both exact Tailscale binaries for known Go vulnerabilities.\n'
  printf 'All findings are retained; no ignore rules or OSTree exclusions. Current Fedora upstream risks are explicitly reported and accepted.\n'
  printf 'Coverage documentation: https://oss.anchore.com/docs/capabilities/grype/\n'
} > "$output/scan-coverage.txt"
cat "$output/scan-coverage.txt"

scratch=$(mktemp -d)
container=
cleanup() {
  [[ -z "$container" ]] || sudo podman rm -f "$container" >/dev/null
  sudo rm -rf "$scratch"
  sudo chown -R "$(id -u):$(id -g)" "$output"
}
trap cleanup EXIT
mkdir -p "$scratch/cache" "$scratch/bin"
# The upstream base is scanned separately, with the same database, for comparison.
sudo podman pull "$base_ref"
sudo podman tag "$base_ref" localhost/tailscale-bootc-base:scan
for candidate in base final; do
  ref=$image
  sbom=sbom.syft.json
  report=vulnerabilities.json
  extra=(-o cyclonedx-json=/results/sbom.cdx.json)
  db_update=false
  if [[ "$candidate" == base ]]; then
    ref=localhost/tailscale-bootc-base:scan
    sbom=base-sbom.syft.json
    report=base-vulnerabilities.json
    extra=()
    db_update=true
  fi
  sudo podman save --format docker-archive --output "$scratch/image.tar" "$ref"
  sudo podman run --rm --pull=newer --user 0 \
    -v "$scratch:/scan:ro" -v "$output:/results" "$syft_image" \
    scan docker-archive:/scan/image.tar -o "syft-json=/results/$sbom" "${extra[@]}"
  sudo rm -f "$scratch/image.tar"
  # Force Fedora distro matching to be verified rather than accepting a scan
  # which silently catalogued no RPMs or misidentified the OS.
  # Syft writes the report as root. Transfer only the generated report to
  # the CI user; parse it without elevated privileges or a filename argument.
  sudo chown --no-dereference "$(id -u):$(id -g)" "$output/$sbom"
  [[ -f "$output/$sbom" && ! -L "$output/$sbom" ]]
  python3 "$evaluator" validate-sbom < "$output/$sbom"
  sudo podman run --rm --pull=newer --user 0 \
    -e GRYPE_DB_CACHE_DIR=/cache -e GRYPE_DB_VALIDATE_AGE=true -e "GRYPE_DB_AUTO_UPDATE=$db_update" \
    -v "$scratch/cache:/cache" -v "$output:/results:ro" "$grype_image" \
    "sbom:/results/$sbom" -o json > "$output/$report"
done

# Associate every HIGH/CRITICAL finding path with its installed RPM owner.
# Non-RPM-owned paths stay unclassified unless they are an exact inherited
# content-addressed OSTree object; the evaluator never uses broad exclusions.
python3 "$evaluator" finding-paths < "$output/vulnerabilities.json" > "$scratch/paths"
{
  printf 'path\tname\tversion\tvendor\n'
  sudo podman run --rm -i --entrypoint /bin/bash "$image" -c '
    while IFS= read -r path; do
      if owners=$(rpm -qf --qf "%{NAME}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\t%{VENDOR}\n" -- "$path" 2>/dev/null); then
        while IFS= read -r owner; do
          printf "%s\t%s\n" "$path" "$owner"
        done <<< "$owners"
      fi
    done
  ' < "$scratch/paths"
} > "$output/rpm-file-owners.tsv"

# Extract the exact scanned image's executables and build provenance. Nothing
# in the VM installs or runs the scanner/compiler.
container=$(sudo podman create "$image")
sudo podman cp "$container:/usr/bin/tailscale" "$scratch/bin/tailscale"
sudo podman cp "$container:/usr/bin/tailscaled" "$scratch/bin/tailscaled"
sudo podman cp "$container:/usr/share/tailscale-build" "$scratch/build"
# Diagnostic-only symbol checks on known base executables. The complete Grype
# module-level report and release threshold remain unchanged. Preserve exact
# executable hashes so the results can be correlated with OSTree objects.
mkdir -p "$scratch/base-bin"
for path in /usr/bin/podman /usr/bin/skopeo /usr/bin/toolbox /usr/libexec/podman/quadlet /usr/libexec/podman/rootlessport; do
  if sudo podman run --rm --entrypoint /usr/bin/test "$image" -f "$path"; then
    sudo podman cp "$container:$path" "$scratch/base-bin/$(basename "$path")"
  fi
done
sudo sh -c 'cat "$1/source.txt" "$1/tailscale.buildinfo" "$1/tailscaled.buildinfo" "$1/dependency.patch"' _ "$scratch/build" > "$output/tailscale-build.txt"

# Govulncheck's text output returns 3 for confirmed findings (1/2 for
# tool/usage errors). Do not mistake a failed installation/network for a finding.
go_status=0
sudo podman run --rm --pull=newer \
  -e GOTOOLCHAIN=local -v "$scratch/bin:/scan:ro" -v "$scratch/base-bin:/base-bin:ro" -v "$output:/results" "$go_image" \
  bash -euc '
    go install golang.org/x/vuln/cmd/govulncheck@v1.11.0
    blocked=0
    for binary in tailscale tailscaled; do
      rc=0
      govulncheck -mode=binary "/scan/$binary" > "/results/govulncheck-$binary.txt" 2>&1 || rc=$?
      cat "/results/govulncheck-$binary.txt"
      case "$rc" in
        0) ;;
        3) blocked=23 ;;
        *) exit 1 ;;
      esac
    done
    # Do not silently downgrade module-level matches based on this evidence.
    # Record tool status separately for manual review of the upstream findings.
    {
      echo "Supplemental symbol checks for installed Fedora executables"
      for binary in /base-bin/*; do
        [[ -f "$binary" ]] || continue
        echo "=== $(basename "$binary") ==="
        sha256sum "$binary"
        rc=0
        govulncheck -mode=binary "$binary" || rc=$?
        echo "govulncheck exit: $rc"
      done
    } > /results/fedora-go-diagnostics.txt 2>&1
    cat /results/fedora-go-diagnostics.txt
    exit "$blocked"
  ' || go_status=$?
[[ "$go_status" == 0 || "$go_status" == 23 ]] || { echo "Govulncheck failed; publication blocked." >&2; exit 1; }

sudo chown -R "$(id -u):$(id -g)" "$output"
status=0
(cd -- "$output" && python3 "$evaluator" evaluate "$go_status") || status=$?
if [[ "$status" == 23 ]]; then
  printf '%s\n' "$image_id" > "$output/scan-gate-blocked"
  echo "Release blocked by completed vulnerability checks." >&2
  exit 23
elif [[ "$status" != 0 ]]; then
  echo "Invalid scan output; publication blocked." >&2
  exit "$status"
fi
printf '%s\n' "$image_id" > "$output/scan-gate-passed"
accepted=$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)["matches"]))' < "$output/accepted-upstream-vulnerabilities.json")
if [[ "$accepted" -gt 0 ]]; then
  echo "::warning::$accepted HIGH/CRITICAL findings accepted in current upstream Fedora packages/objects. See accepted-upstream-vulnerabilities.json."
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf '### Vulnerability policy result\n\n- Fedora package updates available: none at scan time\n- Accepted upstream HIGH/CRITICAL matches: %s\n- Blocking findings: none\n\nAccepted risks are not patched. Review the retained reports.\n' "$accepted" >> "$GITHUB_STEP_SUMMARY"
fi
