#!/usr/bin/env bash
set -euo pipefail
for script in scripts/*.sh tests/*.sh build/*.sh; do
  bash -n "$script"
done
[[ -f Containerfile ]]
# Do not reintroduce a staged /usr/sbin directory onto the merged Fedora base.
if grep -Eq '^COPY --from=tailscale-builder /out/root/? /$' Containerfile ||
   grep -q '[$]root/usr/sbin' build/build-tailscale.sh; then
  echo "Tailscale staging must not overwrite Fedora's merged /usr/sbin." >&2
  exit 1
fi
grep -qx 'COPY --from=tailscale-builder /out/root/usr/bin/tailscaled /usr/bin/tailscaled' Containerfile
grep -qx 'net.ipv4.ip_forward = 1' config/90-tailscale-forwarding.conf
grep -qx 'net.ipv6.conf.all.forwarding = 1' config/90-tailscale-forwarding.conf
grep -qx 'AuthenticationMethods publickey' config/00-appliance.conf
grep -qx 'PubkeyAuthentication yes' config/00-appliance.conf
grep -qx 'PasswordAuthentication no' config/00-appliance.conf
grep -qx 'KbdInteractiveAuthentication no' config/00-appliance.conf
grep -qx 'GSSAPIAuthentication no' config/00-appliance.conf
grep -qx 'HostbasedAuthentication no' config/00-appliance.conf
grep -qx 'PermitRootLogin no' config/00-appliance.conf
grep -qx 'ssh_pwauth: false' config/99-appliance.cfg
grep -qx 'disable_root: true' config/99-appliance.cfg
grep -q 'systemctl mask bootc-fetch-apply-updates.timer' Containerfile
! grep -R -E 'tskey-(auth|api|client)-[a-zA-Z0-9]+' config examples
echo "Static checks passed."

# Test the publish gate without Docker/Podman. Only the image-ID inspection
# call is simulated; missing and mismatched markers must fail closed.
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/results"
cat > "$scratch/bin/sudo" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == "podman image inspect --format {{.Id}} localhost/test:ci" ]]
printf '%s\n' sha256:test-image
MOCK
chmod +x "$scratch/bin/sudo"
check_gate() {
  PATH="$scratch/bin:$PATH" bash scripts/security-gate.sh localhost/test:ci "$scratch/results"
}
if check_gate; then echo "Missing marker accepted" >&2; exit 1; fi
printf '%s\n' sha256:other-image > "$scratch/results/scan-gate-passed"
if check_gate; then echo "Mismatched marker accepted" >&2; exit 1; fi
printf '%s\n' sha256:test-image > "$scratch/results/scan-gate-passed"
check_gate
echo "Security gate tests passed."
PYTHONDONTWRITEBYTECODE=1 python3 tests/test_scan_policy.py

bash tests/cloud-init-status-fixtures.sh

PYTHONDONTWRITEBYTECODE=1 python3 tests/test_renovate_policy.py
