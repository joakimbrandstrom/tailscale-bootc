#!/usr/bin/env bash
set -euo pipefail

local_image=${1:?Usage: publish.sh LOCAL_IMAGE DISK UPDATE_IMAGE}
disk=$(realpath "${2:?Missing tested disk image}")
target=${3:?Missing registry stable ref}
: "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}" "${GITHUB_SHA:?}" "${GH_TOKEN:?}"
[[ "${GITHUB_REF:-}" == refs/heads/main ]] || { echo "Ref is not main" >&2; exit 1; }
image=${target%:stable}
[[ "$target" == "$image:stable" ]] || { echo "Expected :stable target" >&2; exit 1; }
tag="build-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
identity="https://github.com/${GITHUB_REPOSITORY}/.github/workflows/release.yaml@refs/heads/main"
issuer=https://token.actions.githubusercontent.com
mkdir -p dist
# Refuse direct publication of an unscanned or different image as well as CI failures.
bash scripts/security-gate.sh "$local_image"

# The workflow logs in as the GitHub actor before this step. Both tools use
# Docker's auth file. Do not copy the auth config into any build artifact.
sudo podman push --authfile "$HOME/.docker/config.json" \
  --digestfile "$(pwd)/dist/image-digest.txt" "$local_image" "docker://$image:$tag"
digest=$(cat dist/image-digest.txt)
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
ref="$image@$digest"

cosign sign --yes "$ref"
cosign verify --certificate-identity "$identity" --certificate-oidc-issuer "$issuer" "$ref"

# The pristine QCOW2 is unchanged by the VM smoke test; the guest was booted
# using an overlay. Compress for the GitHub release asset size limit.
zstd -T0 -10 "$disk" -o dist/tailscale-bootc-x86_64.qcow2.zst
printf '%s\n' "$ref" > dist/image-reference.txt
(
  cd dist
  sha256sum tailscale-bootc-x86_64.qcow2.zst sbom.cdx.json vulnerabilities.json blocking-vulnerabilities.json accepted-upstream-vulnerabilities.json rpm-update-check.txt rpm-file-owners.tsv rpm-inventory.tsv scan-coverage.txt base-vulnerabilities.json base-sbom.syft.json sbom.syft.json govulncheck-tailscale.txt govulncheck-tailscaled.txt tailscale-build.txt fedora-go-diagnostics.txt image-reference.txt image-digest.txt > SHA256SUMS
  cosign sign-blob --yes --bundle SHA256SUMS.sigstore.json SHA256SUMS
  cosign verify-blob --bundle SHA256SUMS.sigstore.json \
    --certificate-identity "$identity" --certificate-oidc-issuer "$issuer" SHA256SUMS
)
# Promote the exact signed digest, not a rebuild or an untested image.
skopeo copy --preserve-digests --authfile "$HOME/.docker/config.json" "docker://$ref" "docker://$target"
promoted_digest=$(skopeo inspect --authfile "$HOME/.docker/config.json" --format '{{.Digest}}' "docker://$target")
[[ "$promoted_digest" == "$digest" ]]

gh release create "$tag" \
  --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" --title "Tailscale bootc $tag" \
  --notes "Tested x86_64 QCOW2 image. OCI image: $ref. Upgrade channel: $target. Latest available Fedora packages at scan time; known upstream risks may be accepted, see accepted-upstream-vulnerabilities.json. See README for signature verification, provisioning and rollback." \
  dist/tailscale-bootc-x86_64.qcow2.zst dist/SHA256SUMS dist/SHA256SUMS.sigstore.json \
  dist/image-reference.txt dist/image-digest.txt dist/sbom.cdx.json dist/vulnerabilities.json \
  dist/blocking-vulnerabilities.json dist/accepted-upstream-vulnerabilities.json dist/rpm-update-check.txt dist/rpm-file-owners.tsv dist/rpm-inventory.tsv dist/scan-coverage.txt \
  dist/base-vulnerabilities.json dist/base-sbom.syft.json dist/sbom.syft.json dist/govulncheck-tailscale.txt dist/govulncheck-tailscaled.txt dist/tailscale-build.txt dist/fedora-go-diagnostics.txt
