#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

version=${1:?Missing upstream version}
commit=${2:?Missing upstream commit}
xnet=${3:?Missing patched x/net version}
sftp=${4:?Missing patched sftp version}
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$commit" =~ ^[0-9a-f]{40}$ ]]
git clone --depth 1 --branch "$version" https://github.com/tailscale/tailscale.git tailscale
cd tailscale
checked_commit=$(git rev-parse HEAD)
[[ "$checked_commit" == "$commit" ]]
checked_version=$(cat VERSION.txt)
[[ "$checked_version" == "${version#v}" ]]
# GOTOOLCHAIN=local prevents Go silently reverting to the vulnerable toolchain
# or downloading a different compiler. The Go checksum database remains on.
go version
gosumdb=$(go env GOSUMDB)
[[ -n "$gosumdb" && "$gosumdb" != off ]]
# Upgrade only the known vulnerable module and whatever transitive versions
# its updated go.mod requires. Record the exact dependency delta.
apply_floor() {
  local module=$1 minimum=$2 current
  current=$(go list -m -f '{{.Version}}' "$module")
  [[ "$current" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$minimum" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  if [[ "$(printf '%s\n' "$current" "$minimum" | sort -V | tail -n 1)" != "$current" ]]; then
    go get "$module@$minimum"
  fi
}
resolved_version() {
  local module=$1 minimum=$2 resolved
  local replacement_status
  replacement_status=$(go list -m -f '{{if .Replace}}replaced{{else}}original{{end}}' "$module")
  [[ "$replacement_status" == original ]]
  resolved=$(go list -m -f '{{.Version}}' "$module")
  [[ "$resolved" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  [[ "$(printf '%s\n' "$resolved" "$minimum" | sort -V | tail -n 1)" == "$resolved" ]]
  printf '%s\n' "$resolved"
}
# The second floor addresses GO-2026-7077, found in the daemon by Govulncheck.
apply_floor golang.org/x/net "$xnet"
apply_floor github.com/pkg/sftp "$sftp"
resolved_xnet=$(resolved_version golang.org/x/net "$xnet")
resolved_sftp=$(resolved_version github.com/pkg/sftp "$sftp")
go mod download
go mod verify
export GOFLAGS=-mod=readonly
root=/out/root
metadata="$root/usr/share/tailscale-build"
mkdir -p "$metadata" "$root/usr/bin"
./build_dist.sh -o "$root/usr/bin/tailscale" ./cmd/tailscale
./build_dist.sh -o "$root/usr/bin/tailscaled" ./cmd/tailscaled
for binary in "$root/usr/bin/tailscale" "$root/usr/bin/tailscaled"; do
  go version -m "$binary" | tee "$metadata/$(basename "$binary").buildinfo"
  grep -F $'\tdep\tgolang.org/x/net\t'"$resolved_xnet"$'\t' "$metadata/$(basename "$binary").buildinfo"
  # Check the embedded compiler, not just the builder's Go version.
  grep -F ": $(go env GOVERSION)" "$metadata/$(basename "$binary").buildinfo"
done
# This module is present in tailscaled, not necessarily in the CLI.
grep -F $'\tdep\tgithub.com/pkg/sftp\t'"$resolved_sftp"$'\t' "$metadata/tailscaled.buildinfo"
install -D -m 0644 cmd/tailscaled/tailscaled.service "$root/usr/lib/systemd/system/tailscaled.service"
install -D -m 0644 cmd/tailscaled/tailscaled.defaults "$root/etc/default/tailscaled"
install -D -m 0644 LICENSE "$root/usr/share/licenses/tailscale/LICENSE"
# Preserve notices from every module used in the two binaries.
go list -deps -f '{{with .Module}}{{.Path}} {{.Dir}}{{end}}' ./cmd/tailscale ./cmd/tailscaled | sort -u |
while read -r module dir; do
  [[ -n "$module" && -n "$dir" ]] || continue
  for notice in "$dir"/LICENSE* "$dir"/COPYING* "$dir"/NOTICE*; do
    [[ -f "$notice" ]] || continue
    install -D -m 0644 "$notice" "$root/usr/share/licenses/tailscale/dependencies/$module/$(basename "$notice")"
  done
done
printf 'upstream_version=%s\nupstream_commit=%s\ngo=%s\nx_net=%s\nsftp=%s\n' \
  "$version" "$commit" "$(go env GOVERSION)" "$resolved_xnet" "$resolved_sftp" > "$metadata/source.txt"
git diff -- go.mod go.sum > "$metadata/dependency.patch"
cp go.mod go.sum "$metadata/"
go list -m all > "$metadata/modules.txt"
go clean -cache -modcache
