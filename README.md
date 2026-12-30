# Tailscale bootc

An image-mode Linux VM appliance for running a dedicated Tailscale subnet router.
The full OS is delivered through an OCI image; upgrades are transactional and
do not require installing packages on a live VM.

**Status:** initial implementation. The release workflow must finish successfully
before the first downloadable VM image and stable OCI image are available.

## What's included

- CentOS Stream 10 bootc x86_64 base (CPU must support x86-64-v3).
- Tailscale stable RPM, started as a native systemd service.
- IPv4 and IPv6 forwarding; SELinux remains enforcing.
- QEMU guest agent and Cloud-init (NoCloud / ConfigDrive).
- SSH public-key access; password authentication and direct root login disabled.
- GitHub Actions for builds, vulnerability scanning, CycloneDX SBOM, QEMU boot
  testing, signed OCI images and compressed QCOW2 releases.
- No tailnet, authentication key, subnet selection or personal network configuration
  in the image.

## Install on Proxmox

1. Download the latest tested x86_64 QCOW2 from
   [Releases](https://github.com/joakimbrandstrom/tailscale-bootc/releases).
2. Download its checksum manifest, Sigstore bundle and other assets. Verify
   the signature and checksums before using the disk (see below).
3. Decompress with `unzstd tailscale-bootc-x86_64.qcow2.zst`.
4. Create a VM (suggested starting point: 1–2 vCPU, 2–4 GiB RAM, 16+ GiB disk).
   Use CPU type `host` or another x86-64-v3 compatible model.
   Import the QCOW2 as the boot disk, use a VirtIO network device, enable the
   QEMU guest agent and attach a Cloud-init drive. Use the same boot mode as
   the tested disk (legacy BIOS in the CI QEMU test).
5. Configure the Cloud-init username and SSH public key (and IP details, if
   DHCP is not desired). The VM has no baked-in login credential. For custom
   user-data see [the example](examples/user-data.yaml).
6. Boot the VM, connect using SSH, then enroll it in your tailnet.

Example import (choose your own VM ID, storage and bridge; this does not create
the VM):

```bash
qm importdisk <VMID> tailscale-bootc-x86_64.qcow2 <STORAGE>
```

Attach the resulting unused disk, select it as the boot device, and enable the
guest agent and Cloud-init in Proxmox before first boot.

### Configure routing

The daemon runs at startup, but the VM does not join any tailnet or advertise
any route until an administrator configures it. In this example, replace the
documentation-only address range with your actual approved subnet.

```bash
sudo tailscale up
sudo tailscale set --advertise-routes=192.0.2.0/24
sudo tailscale status
```

Approve the route in the Tailscale admin console and configure tailnet grants
for the intended destinations and ports. Put the VM on a network that is
allowed to reach only the intended services, and keep the upstream firewall
policy restrictive. Do not advertise unintended networks or configure an exit
node unless you specifically intend to provide that access.

Tailscale uses its standard Linux default subnet-route SNAT behaviour. If you
disable SNAT, configure return routes and test firewall policy explicitly.

For unattended enrollment, inject a short-lived, appropriately tagged
authentication key at deployment time through your secret-management
mechanism, never through an image layer or repository. Keep the node state
(`/var/lib/tailscale`) private and persistent. Do not clone an already
enrolled disk: cloned nodes must enroll independently.

## Verify the published artifacts

The release pipeline uses GitHub Actions OIDC keyless Cosign signatures.
For an OCI image use the immutable reference from `image-reference.txt`:

```bash
cosign verify \
  --certificate-identity 'https://github.com/joakimbrandstrom/tailscale-bootc/.github/workflows/release.yaml@refs/heads/main' \
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
  "$(cat image-reference.txt)"
```

Verify the release manifest and all downloaded files:

```bash
cosign verify-blob \
  --bundle SHA256SUMS.sigstore.json \
  --certificate-identity 'https://github.com/joakimbrandstrom/tailscale-bootc/.github/workflows/release.yaml@refs/heads/main' \
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
  SHA256SUMS
sha256sum --check SHA256SUMS
```

The stable registry reference is
`ghcr.io/joakimbrandstrom/tailscale-bootc:stable`. GitHub may create a GHCR
package as **private** on first publication; the maintainer must make the
package public in its settings for anonymous VM pulls (or provide registry
credentials on each deployment).

## OS updates

Pushes to main and a weekly schedule rebuild the image from the moving CentOS
base and Tailscale's stable RPM repository. Only an image passing the build,
scan and QEMU checks is signed and promoted to `stable`.

On the VM:

```bash
sudo bootc status
sudo bootc upgrade
sudo systemctl reboot
```

A reboot is required to activate the staged OS; it interrupts router service.
If needed, roll back to the previous deployment:

```bash
sudo bootc rollback
sudo systemctl reboot
```

The default bootc automatic fetch/apply timer is masked in this image to avoid
unexpected network outages. Keep identity/state backups separate from OS
rollback.

### Enable upstream automated updates (opt-in)

The upstream `bootc-fetch-apply-updates.timer` activates a service which
can apply an update and reboot the VM. Configure this only on a stable,
deployed appliance, once its registry access and trust policy work and
you can tolerate an interruption of subnet routing. A test-only disk is
not an appropriate production deployment.

First unmask the timer, but do not start it until you have inspected the
installed units:

```bash
sudo systemctl unmask bootc-fetch-apply-updates.timer
systemctl cat bootc-fetch-apply-updates.timer bootc-fetch-apply-updates.service
```

By default, the upstream unit can run relative to boot rather than during
a fixed maintenance window. To set your own schedule, use a persistent
systemd drop-in on the guest:

```bash
sudo systemctl edit bootc-fetch-apply-updates.timer
```

For example, check for updates every Sunday at 04:00 in the VM's local
timezone. The empty calendar assignment resets inherited timer triggers;
`Persistent=false` avoids a missed calendar run immediately upon the
next startup. The update download and reboot may happen later than the
timer trigger, so allow a sufficiently long maintenance window.

```ini
[Timer]
OnCalendar=
OnCalendar=Sun *-*-* 04:00:00
RandomizedDelaySec=0
AccuracySec=1min
Persistent=false
```

Then enable and start the timer, verify its next run and inspect the
service logs:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now bootc-fetch-apply-updates.timer
systemctl list-timers --all bootc-fetch-apply-updates.timer
sudo journalctl -u bootc-fetch-apply-updates.service
sudo bootc status
```

To return to controlled manual updates, disable and mask the timer:

```bash
sudo systemctl disable --now bootc-fetch-apply-updates.timer
sudo systemctl mask bootc-fetch-apply-updates.timer
```

This stops future timer activations; it does not cancel an already running
upgrade. Disable automated updates before a manual rollback to avoid the
timer immediately restaging the newer image; check the timer state again
after rollback because deployments can carry different `/etc` state.

See [upstream bootc upgrade documentation](https://github.com/bootc-dev/bootc/blob/main/docs/src/bootc-upgrades.7.md)
and [systemd.timer](https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html).

**Trust boundary:** signatures are published and verified in CI. The default VM
does not install a custom Sigstore-enforcing containers policy; `bootc upgrade`
uses the configured registry trust policy, not automatic keyless signature
enforcement. For strict end-to-end signature enforcement, configure and test a
site-specific signing policy before enabling unattended updates. Avoid
insecure registry settings.

## Local development

Run from the root of this repo on a disposable Linux x86_64 build host with
rootful Podman, sufficient free disk space, Python 3, QEMU, cloud-image-utils and zstd.
Image Builder needs privileged access to create disk images.

```bash
bash tests/static.sh
bash scripts/build.sh localhost/tailscale-bootc:dev
bash scripts/scan.sh localhost/tailscale-bootc:dev
bash scripts/disk.sh localhost/tailscale-bootc:dev ghcr.io/joakimbrandstrom/tailscale-bootc:stable
# Supply the exact QCOW2 path emitted by disk.sh:
bash tests/vm-smoke.sh output/<path-to-image.qcow2> ghcr.io/joakimbrandstrom/tailscale-bootc:stable
```

No publishing credentials are needed to run tests. CI creates a temporary
QEMU overlay and NoCloud seed with an ephemeral SSH key; the released disk
is unchanged. The guest test checks SELinux, forwarding sysctls, Tailscale
and guest-agent service health, Cloud-init provisioning, the embedded update
channel, and packet forwarding across isolated virtual interfaces. It does
not authenticate to Tailscale or test real tailnet grants, exit nodes,
throughput or Proxmox/UniFi integration.

The detected-vulnerability gate blocks fixable HIGH and CRITICAL findings.
Unfixed issues remain in the full vulnerability report. Scanner errors also
block publication. Functional disk-building and QEMU tests continue after
a scan failure so independent boot problems are visible in the same run.
The final gate fails the workflow and blocks signing and publication unless
the exact image passed the scan.

### Test-only builds when security blocks a release

If the scanner completes and reports blocking vulnerability findings **and**
the QCOW2 passes the VM smoke test, the release workflow uploads a temporary
`TEST-ONLY-UNRELEASED-tailscale-bootc-x86_64-<run-id>` Actions artifact.
Find it under the specific [Actions run](https://github.com/joakimbrandstrom/tailscale-bootc/actions).
It contains a compressed disk, the vulnerability reports, SBOM, RPM inventory,
a clear warning notice and SHA256 checksums. The artifact expires after seven
days and is not signed, published to GHCR or listed as a GitHub Release.
A scanner error, missing report or unsuccessful VM test produces no test disk.

This is for isolated, disposable VM validation only. Do not enroll it in a real
tailnet or access sensitive networks; its configured stable update reference
may not exist yet. The workflow deliberately remains red at the vulnerability
gate. Wait for a signed stable release before deploying the router.

The first pipeline on December 30, 2026 passed the container build but
reported HIGH-severity Go and Go-module findings in the upstream base and
the official Tailscale 1.106.6 RPM. A fix to a Go library in Trivy does not
necessarily mean a fixed vendor RPM is available. The project does not
silence those findings or substitute an unreviewed build.

**Coverage limitation:** [Trivy does not support CentOS Stream OS vulnerability
matching](https://trivy.dev/docs/latest/guide/coverage/os/). A pass of the
detected-vulnerability gate is therefore not a full OS vulnerability
assessment. The workflow retains `rpm-inventory.tsv` (the installed RPMs)
and `scan-coverage.txt` alongside the SBOM, full vulnerability report and
`blocking-vulnerabilities.json`. Review the RPM inventory against vendor
advisories independently; evaluate a supported distribution/scanner before
claiming complete OS vulnerability coverage.

## Reference documentation

- [Tailscale for Linux](https://tailscale.com/docs/install/linux)
- [Tailscale subnet routers](https://tailscale.com/docs/features/subnet-routers)
- [Tailscale stable packages](https://pkgs.tailscale.com/stable/)
- [bootc](https://github.com/bootc-dev/bootc)
- [OSBuild image-builder](https://github.com/osbuild/image-builder)
- [Cosign](https://docs.sigstore.dev/cosign/)
