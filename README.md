# Tailscale bootc

[![Build and release](https://github.com/joakimbrandstrom/tailscale-bootc/actions/workflows/release.yaml/badge.svg?branch=main)](https://github.com/joakimbrandstrom/tailscale-bootc/actions/workflows/release.yaml?query=branch%3Amain)
[![Latest release](https://img.shields.io/github/v/release/joakimbrandstrom/tailscale-bootc?sort=date&display_name=tag)](https://github.com/joakimbrandstrom/tailscale-bootc/releases/latest)

[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=joakimbrandstrom_tailscale-bootc&metric=alert_status)](https://sonarcloud.io/dashboard?id=joakimbrandstrom_tailscale-bootc&branch=main)
[![Security Rating](https://sonarcloud.io/api/project_badges/measure?project=joakimbrandstrom_tailscale-bootc&metric=security_rating)](https://sonarcloud.io/dashboard?id=joakimbrandstrom_tailscale-bootc&branch=main)
[![Reliability Rating](https://sonarcloud.io/api/project_badges/measure?project=joakimbrandstrom_tailscale-bootc&metric=reliability_rating)](https://sonarcloud.io/dashboard?id=joakimbrandstrom_tailscale-bootc&branch=main)
[![Maintainability Rating](https://sonarcloud.io/api/project_badges/measure?project=joakimbrandstrom_tailscale-bootc&metric=sqale_rating)](https://sonarcloud.io/dashboard?id=joakimbrandstrom_tailscale-bootc&branch=main)

An image-mode Linux VM appliance for running a dedicated Tailscale subnet router,
with optional exit-node support.
The full OS is delivered through an OCI image; upgrades are transactional and
do not require installing packages on a live VM.

Download the latest tested VM image and release assets from
[GitHub Releases](https://github.com/joakimbrandstrom/tailscale-bootc/releases/latest).

## What's included

- Fedora 45 bootc x86_64 base with current Fedora package updates.
- Tailscale built from a reviewed upstream stable source tag and commit, with patched Go dependencies, started as a native systemd service.
- IPv4 and IPv6 forwarding for subnet routing and optional internet egress;
  SELinux remains enforcing.
- QEMU guest agent and Cloud-init (NoCloud / ConfigDrive).
- SSH public-key-only access; password, keyboard-interactive, GSSAPI, host-based
  authentication and direct root login disabled.
- GitHub Actions for builds, vulnerability scanning, CycloneDX SBOM, QEMU boot
  testing, signed OCI images and compressed QCOW2 releases.
- No tailnet, authentication key, subnet selection or personal network configuration
  in the image. Exit-node advertisement is disabled by default.

## Install on Proxmox

1. Download the latest tested x86_64 QCOW2 from
   [Releases](https://github.com/joakimbrandstrom/tailscale-bootc/releases).
2. Download its checksum manifest, Sigstore bundle and other assets. Verify
   the signature and checksums before using the disk (see below).
3. Decompress with `unzstd tailscale-bootc-x86_64.qcow2.zst`.
4. Create a VM (suggested starting point: 1–2 vCPU, 2–4 GiB RAM, 16+ GiB disk).
   Use CPU type `host` or a compatible x86_64 CPU model.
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

### SSH key-only access

The image configures OpenSSH in `/etc/ssh/sshd_config.d/00-appliance.conf`.
It explicitly requires public-key authentication
(`AuthenticationMethods publickey`), disables password and interactive
authentication, and rejects direct root logins, including with a key.
Provision a non-root user and its public key through Proxmox Cloud-init
before the first boot. Do not copy the private key to the VM or set a
Cloud-init SSH password. Use the same key-based OpenSSH access over the
LAN or Tailscale; this image does not enable the separate Tailscale SSH
feature.

After provisioning, verify the effective configuration:

```bash
sudo sshd -T | grep -E '^(authenticationmethods|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|gssapiauthentication|hostbasedauthentication|permitrootlogin) '
```

Expect `authenticationmethods publickey`, `pubkeyauthentication yes` and
`no` for the other listed settings. Keep Proxmox console/rescue access
available and verify a valid key login before upgrading an existing VM.
The deployment policy applies to the image's default OpenSSH configuration;
an administrator with root access or custom Cloud-init/SSH configuration
can still change persistent `/etc` settings.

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

### Use the VM as an exit node (opt-in)

The same VM can act as a subnet router, an exit node, or both. The image
already enables IPv4 and IPv6 forwarding and includes nftables. No additional
packages or separate image are needed. Exit-node advertisement is off until
you explicitly enable it.

1. Enroll the VM in your tailnet as described above, then run:

   ```bash
   sudo tailscale set --advertise-exit-node
   sudo tailscale status
   ```

   The command preserves any existing advertised subnet routes.
2. In the [Tailscale admin console](https://login.tailscale.com/admin/machines),
   select the VM, edit its route settings, and approve its use as an exit node.
   Approve subnet routes separately if the VM also provides subnet access.
3. Review your tailnet policy. If you use custom grants or ACLs, authorize
   only the intended users/devices to access `autogroup:internet`.
   Keep access to internal subnets and to the VM itself separately restricted.
   For details, see [Tailscale's exit-node configuration guide](https://tailscale.com/docs/features/exit-nodes/configure).
4. On each client, select the approved exit node in the Tailscale app. On
   Linux, replace the placeholder with the VM's Tailscale IP:

   ```bash
   sudo tailscale set --exit-node=<EXIT_NODE_IP>
   ```

   Allow the client's own local LAN access only if needed (the
   `--exit-node-allow-lan-access=true` option). This is separate from accessing
   the subnet routes advertised through Tailscale.

#### Verify internet egress

- Before and after selecting the exit node, check the client's public IPv4
  address using a trusted IP-check service. It should use the VM's expected
  upstream egress address when the exit node is selected.
- If the upstream network provides IPv6 internet access, verify IPv6 egress
  the same way. On the VM, check that `ip -6 route show default` reports a
  usable default route. Forwarding alone does not provide upstream IPv6.
- Verify DNS resolution and access to intended subnet routes from an
  authorized client. Check that unauthorized users cannot access protected
  subnets or use the exit node.
- Keep upstream firewall rules restrictive. If firewalld interferes with
  masquerading, consult the configuration guide above and scope any
  workaround to the intended egress zone. Do not disable the firewall.
- If the VM uses a dedicated VLAN routed through an upstream VPN, independently
  verify the expected VPN egress address, DNS and IPv6 behaviour. Test that
  internet traffic cannot fall back to the normal WAN when the upstream
  VPN is unavailable. The image itself does not configure or enforce this
  upstream policy.

To stop advertising the exit node without changing subnet routes:

```bash
sudo tailscale set --advertise-exit-node=false
```

To stop using an exit node on a Linux client:

```bash
sudo tailscale set --exit-node=
```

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

Pushes to main and a daily schedule rebuild the image from the current Fedora
bootc base and Fedora package updates. Tailscale is built from a pinned, reviewed
upstream release (see below). Only an image passing the build, vulnerability
checks and QEMU checks is signed and promoted to `stable`.
A new upstream Fedora major version requires an evaluated upgrade; do not
assume indefinite support for Fedora 45.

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
channel, and that no routes (including exit-node defaults) are advertised by
a fresh VM. CI establishes a public-key-only SSH connection, verifies the
effective SSH configuration after Cloud-init and requires the live SSH
server to reject a fresh connection without a key while advertising only
the public-key method. It also verifies IPv4 and IPv6 packet forwarding
between isolated virtual interfaces, then simulates internet egress: a
synthetic WAN peer has no return routes to the client, so ICMP replies require source NAT. The test
checks temporary nftables masquerade counters for both address families.
All test networking and rules are removed; the release disk is unchanged.

This checks the guest's Linux routing and NAT prerequisites, not Tailscale's
authenticated data plane or its own dynamically generated firewall rules.
CI does not log in to a tailnet or use real internet traffic for this test.
Tailnet grants, client exit-node selection, DNS, throughput and Proxmox/UniFi
integration require deployment-time validation (see the exit-node guide above).

The guest test requires completed NoCloud provisioning and the requested
effective hostname. Fedora Cloud-init may report a recoverable hostname
warning even when the requested hostname has been applied (exit code 2).
The smoke test accepts only the exact observed hostname warning, with no
other errors or warnings and a matching effective hostname. It does not
suppress Cloud-init warnings in the image. All remaining service, network
forwarding and security checks must still pass. Static hostname persistence
across a reboot is not tested by this single-boot smoke test.

### Release policy: use the latest available upstream packages

Every build refreshes and upgrades Fedora packages. A separate DNF check of
the exact candidate against the official Fedora release and updates repositories
must confirm no available updates. An unavailable repository, failed check or
available package update blocks promotion; the next build must retry.

| Finding | Release decision |
| --- | --- |
| HIGH/CRITICAL in a current Fedora RPM (including an embedded Go/Python dependency) | Accept and report; wait for a Fedora package update |
| HIGH/CRITICAL in an exact, content-addressed OSTree object inherited from the scanned Fedora base | Accept and report; wait for an upstream base update |
| Fixable HIGH/CRITICAL outside verified upstream Fedora packages/objects | Block |
| Govulncheck finding in the locally built Tailscale binaries | Block; this project can update its compiler/dependencies |
| Other Grype findings | Report |
| Scanner failure, missing/invalid evidence, ignored matches, failed VM test | Block |

No vulnerability is suppressed. A passing gate means the candidate meets this
risk-acceptance policy, not that it is vulnerability-free. A fixed *library*
version in a vulnerability database is not necessarily a shipped Fedora RPM
update. The separate `accepted-upstream-vulnerabilities.json` report records
the finding, exact path/RPM evidence, and acceptance reason. The complete Grype
reports remain available regardless of policy.

Functional disk-building and QEMU tests continue after scan failures so
independent boot problems are visible. Signing and promotion require both the
VM test and a scan pass for the exact image.

### Test-only builds when security blocks a release

If the scanner completes and reports blocking vulnerability findings **and**
the QCOW2 passes the VM smoke test, the release workflow or same-repository
PR validation workflow uploads a temporary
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

## Supply-chain and vulnerability remediation

The initial CentOS Stream build used the vendor Tailscale 1.106.6 RPM. It
had known vulnerabilities in embedded Go 1.27.4 and golang.org/x/net 0.62.0;
updating a separate Go RPM could not patch an already-compiled binary.

This project builds the same upstream OSS release using Go 1.27.5 and a
minimum x/net 0.64.0 and github.com/pkg/sftp 1.13.13 (GO-2026-7077),
keeping newer upstream dependencies if present. The
upstream tag must resolve to the pinned commit. Go's normal module checksum
verification is enabled; build metadata and the actual dependency patch are
retained. Only the two binaries, upstream systemd unit, defaults, and
license/build records are copied into the runtime image. This is a
project-built OSS binary, not an official Tailscale RPM. No compiler is
required in the VM.

### SonarQube Cloud code analysis

SonarQube Cloud analyzes the repository source independently of the appliance
CVE gate. The scanner evaluation CLI reads JSON on standard input and evaluates
fixed evidence files in the scan output directory, without running Python
as root or accepting arbitrary path arguments. The scan output directory is
operator-controlled and should not be shared with untrusted writers.

The `Containerfile` intentionally retains the Fedora bootc base's default
root user. This image is an operating system root filesystem intended to boot
into systemd in a VM, not an ordinary application container. OS package
installation, boot configuration and native system services require this context.
Do not add an artificial non-root `USER` just to satisfy Sonar rule
`docker:S6471`. Review the individual finding in SonarQube Cloud and, if
accepted by the maintainer, record this rationale against that specific issue.
This is not a blanket exception for containers or other security findings.
SSH root login and password authentication remain disabled.

### Automatic upstream dependency updates (one-time GitHub setup)

The repository includes [Renovate](https://docs.renovatebot.com/) configuration
to automatically detect and merge routine version bumps. This is separate
from the opt-in bootc update timer inside each deployed VM.

1. In [Settings → Branches](https://github.com/joakimbrandstrom/tailscale-bootc/settings/branches),
   protect `main`: require pull requests and require the GitHub Actions
   **`test`** check from the **Test proposed changes** workflow to pass.
   Require branches to be up to date before merging. Do not require human
   review for routine updates; do not allow bypass of the required check.
   This ensures a missing or failed test cannot be treated as approval.
2. Install the [Renovate GitHub App](https://github.com/apps/renovate)
   for **only this repository**, if it is not already installed.
   The hosted app reads `renovate.json` and runs without a self-hosted
   runner, PAT or scheduled maintenance job of your own.
3. Check the Renovate Dependency Dashboard issue and the first update PR.
   Its PR body should indicate automatic merging is enabled and the
   `test` job must pass before it can merge. Renovate performs the merge
   itself; GitHub's native "Allow auto-merge" setting is not needed.

| Dependency | Update policy |
|---|---|
| Tailscale stable release (even minor), Go compiler, x/net and sftp | Automatic minor/patch bumps in a grouped PR; Tailscale tag and exact commit advance together |
| Syft, Grype and govulncheck | Automatic minor/patch bumps in a grouped PR |
| Existing pinned GitHub Actions | Automatic minor/patch bumps in a grouped PR; SHA pins retained |
| Major releases, Fedora major upgrade, replacements and same-version digest/commit changes | Approval in the Dependency Dashboard and manual review |

Renovate waits for successful PR checks and rebases stale branches before
merging. Only known routine dependencies are eligible for automatic merging.
A passing PR still triggers the normal main-branch release pipeline, which
rebuilds, scans and tests the resulting image before signing and promoting
it. A failed PR check leaves the PR open; a failed build, scan or VM test cannot
promote a new `stable` image. The CVE policy is unchanged.
The daily Fedora rebuild also continues independently.

Tailscale's source tag and commit stay pinned; the daily rebuild does not
blindly follow a moving Git tag. When upstream includes the fixes, remove
any unnecessary local dependency override. Review failed updates and major
upgrades occasionally via the Dependency Dashboard.

Syft produces an inventory and CycloneDX SBOM. Grype scans an exact,
digest-resolved unmodified Fedora base and the final squashed image against
the same database. Both reports include finding locations; comparison
distinguishes existing base findings from candidate package versions without
excluding OSTree objects. CI verifies that both scanners recognize Fedora and
that an RPM inventory is present. Govulncheck evaluates the exact CLI and
daemon binaries copied out of the candidate image; neither finding count nor
a clean scan proves exploitability or absence of all vulnerabilities.

The signed release (or clearly marked isolated-test artifact) retains:

- `vulnerabilities.json`, `blocking-vulnerabilities.json`, `accepted-upstream-vulnerabilities.json` and `base-vulnerabilities.json`
- `sbom.cdx.json`, `sbom.syft.json`, `base-sbom.syft.json`
- `govulncheck-tailscale.txt` and `govulncheck-tailscaled.txt`
- `tailscale-build.txt` (upstream commit, compiler, module versions and patch),
  `rpm-inventory.tsv`, `rpm-update-check.txt` (DNF freshness evidence),
  `rpm-file-owners.tsv` (finding-to-RPM evidence) and `scan-coverage.txt`
- `fedora-go-diagnostics.txt` (supplemental symbol-level checks and file hashes
  for inherited Fedora Go executables, not a basis for ignoring module matches)

Initial Fedora validation confirmed that both locally built Tailscale binaries
pass Govulncheck. Fedora's current Podman/Skopeo packages still have vulnerable
embedded dependency symbols, Toolbox also has findings, and Cloud-init pulls
in vulnerable OAuthlib. Podman and Skopeo are required by the packaged bootc
runtime; do not remove them or ignore base image matches. If all available
Fedora updates are installed and the provenance of a finding is verified,
these known upstream risks are accepted for stable promotion after VM
validation. Daily builds install patched upstream packages when available.
Review the accepted-risk report on every release; this does not prove that
a finding is unexploitable or that no patch exists outside Fedora's repositories.

Do not use a successful scan to infer full security coverage. Never delete
OSTree storage to silence alerts or bypass the gate. If a fix is available
from Fedora, rebuild the image. Keep the upstream Tailscale source pin and Go
dependency versions current via CI-gated Renovate updates.

The image includes a bootc install configuration declaring XFS as its
underlying root filesystem; this is required for the image-builder manifest.
The image includes Fedora GRUB BIOS installation tools and modules for
the QCOW2/Proxmox boot path. Both Tailscale executables are staged into
`/usr/bin` to preserve Fedora’s merged `/usr/sbin` layout. The completed
container is checked for the legacy bootloader and service paths before disk creation.
Cloud-init does not try to resize the immutable root filesystem. Configure
disk size using image-builder or Proxmox and manage underlying writable
storage expansion separately.

## Reference documentation

- [Tailscale for Linux](https://tailscale.com/docs/install/linux)
- [Tailscale subnet routers](https://tailscale.com/docs/features/subnet-routers)
- [Configure an exit node](https://tailscale.com/docs/features/exit-nodes/configure)
- [Use an exit node](https://tailscale.com/docs/features/exit-nodes/use)
- [Tailscale stable packages](https://pkgs.tailscale.com/stable/)
- [bootc](https://github.com/bootc-dev/bootc)
- [OSBuild image-builder](https://github.com/osbuild/image-builder)
- [Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/)
- [Syft](https://github.com/anchore/syft)
- [Grype](https://github.com/anchore/grype)
- [Govulncheck](https://pkg.go.dev/golang.org/x/vuln/cmd/govulncheck)
- [Cosign](https://docs.sigstore.dev/cosign/)
