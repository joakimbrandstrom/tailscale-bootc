#!/usr/bin/env bash
set -euo pipefail

version=${1:?Missing upstream version}
commit=${2:?Missing upstream commit}
xnet=${3:?Missing patched x/net version}
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$commit" =~ ^[0-9a-f]{40}$ ]]
git clone --depth 1 --branch "$version" https://github.com/tailscale/tailscale.git tailscale
cd tailscale
test "$(git rev-parse HEAD)" = "$commit"
test "$(cat VERSION.txt)" = "${version#v}"
# GOTOOLCHAIN=local prevents Go silently reverting to the vulnerable toolchain
# or downloading a different compiler. The Go checksum database remains on.
go version
test "$(go env GOSUMDB)" != off
# Upgrade only the known vulnerable module and whatever transitive versions
# its updated go.mod requires. Record the exact dependency delta.
current_xnet=$(go list -m -f '{{.Version}}' golang.org/x/net)
[[ "$current_xnet" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$xnet" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
# Treat the requested patch as a minimum, never downgrade a newer upstream.
if [[ "$(printf '%s\n' "$current_xnet" "$xnet" | sort -V | tail -n 1)" != "$current_xnet" ]]; then
  go get "golang.org/x/net@$xnet"
fi
test "$(go list -m -f '{{if .Replace}}replaced{{else}}original{{end}}' golang.org/x/net)" = original
resolved_xnet=$(go list -m -f '{{.Version}}' golang.org/x/net)
test "$(printf '%s\n' "$resolved_xnet" "$xnet" | sort -V | tail -n 1)" = "$resolved_xnet"
go mod download
go mod verify
export GOFLAGS=-mod=readonly
root=/out/root
metadata="$root/usr/share/tailscale-build"
mkdir -p "$metadata" "$root/usr/bin" "$root/usr/sbin"
./build_dist.sh -o "$root/usr/bin/tailscale" ./cmd/tailscale
./build_dist.sh -o "$root/usr/sbin/tailscaled" ./cmd/tailscaled
for binary in "$root/usr/bin/tailscale" "$root/usr/sbin/tailscaled"; do
  go version -m "$binary" | tee "$metadata/$(basename "$binary").buildinfo"
  grep -F $'\tdep\tgolang.org/x/net\t'"$resolved_xnet"$'\t' "$metadata/$(basename "$binary").buildinfo"
  # Check the embedded compiler, not just the builder's Go version.
  grep -F ": $(go env GOVERSION)" "$metadata/$(basename "$binary").buildinfo"
done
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
printf 'upstream_version=%s\nupstream_commit=%s\ngo=%s\nx_net=%s\n' \
  "$version" "$commit" "$(go env GOVERSION)" "$resolved_xnet" > "$metadata/source.txt"
git diff -- go.mod go.sum > "$metadata/dependency.patch"
cp go.mod go.sum "$metadata/"
go list -m all > "$metadata/modules.txt"
go clean -cache -modcache
