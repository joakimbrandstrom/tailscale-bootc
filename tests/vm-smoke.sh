#!/usr/bin/env bash
set -euo pipefail

disk=$(realpath "${1:?Usage: vm-smoke.sh DISK UPDATE_IMAGE}")
target=${2:?Expected bootc image reference}
expected_hostname=smoke-test
tmp=$(mktemp -d)
qemu_pid=
cleanup() {
  if [[ -n "$qemu_pid" ]]; then
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
  fi
  if [[ -f "$tmp/serial.log" ]]; then tail -n 100 "$tmp/serial.log"; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
# Boot a copy-on-write overlay so the release disk never contains CI keys,
# machine identity, cloud-init state, or test data.
qemu-img create -f qcow2 -F qcow2 -b "$disk" "$tmp/overlay.qcow2"
ssh-keygen -q -t ed25519 -N '' -f "$tmp/id_ed25519"
cat > "$tmp/user-data" <<CLOUD
#cloud-config
users:
  - name: ci
    groups: [wheel]
    shell: /bin/bash
    lock_passwd: true
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    ssh_authorized_keys:
      - $(cat "$tmp/id_ed25519.pub")
ssh_pwauth: false
CLOUD
printf 'instance-id: smoke-test\nlocal-hostname: %s\n' "$expected_hostname" > "$tmp/meta-data"
cloud-localds "$tmp/seed.iso" "$tmp/user-data" "$tmp/meta-data"
# Use host CPU with KVM; QEMU's max
# model is the TCG fallback for runners without usable nested virtualization.
accel=(-accel tcg -cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  accel=(-accel kvm -cpu host)
fi
qemu-system-x86_64 "${accel[@]}" -m 4096 -smp 2 \
  -display none -serial "file:$tmp/serial.log" \
  -drive "file=$tmp/overlay.qcow2,if=virtio,format=qcow2" \
  -drive "file=$tmp/seed.iso,if=virtio,format=raw,readonly=on" \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=net0 \
  -device virtio-serial-pci \
  -chardev socket,id=qga,path="$tmp/qga.sock",server=on,wait=off \
  -device virtserialport,chardev=qga,name=org.qemu.guest_agent.0 &
qemu_pid=$!
# Ignore the runner's SSH config and agent so only the test key is usable.
ssh_opts=(-F /dev/null -p 2222 -o BatchMode=yes -o ConnectTimeout=5
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$tmp/known_hosts"
  -o IdentitiesOnly=yes -o IdentityAgent=none)
key_opts=(-i "$tmp/id_ed25519" -o PreferredAuthentications=publickey
  -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no)
ready=false
for ((i=0; i<180; i++)); do
  kill -0 "$qemu_pid" || exit 1
  if ssh "${ssh_opts[@]}" "${key_opts[@]}" ci@127.0.0.1 'true' 2>/dev/null; then
    ready=true
    break
  fi
  sleep 5
done
"$ready" || { echo "Guest SSH did not become ready" >&2; exit 1; }
# Send script via stdin. The target is a fixed registry reference in CI.
if ssh "${ssh_opts[@]}" "${key_opts[@]}" ci@127.0.0.1 sudo bash -s -- "$target" "$expected_hostname" < tests/guest-smoke.sh; then
  # The prior key-only login proves the server is reachable. Now connect
  # without offering an authentication credential and require the live
  # server to advertise exactly publickey, not password or keyboard-interactive.
  rejected_rc=0
  rejected=$(LC_ALL=C ssh "${ssh_opts[@]}" -o PubkeyAuthentication=no \
    -o PreferredAuthentications=none ci@127.0.0.1 true 2>&1) || rejected_rc=$?
  # OpenSSH may terminate its error line with CRLF.
  rejected=${rejected//$'\r'/}
  if [[ "$rejected_rc" != 255 ]] ||
     ! grep -Fxq 'ci@127.0.0.1: Permission denied (publickey).' <<< "$rejected"; then
    echo "Expected the live SSH server to reject login without a key and offer only publickey." >&2
    printf '%s\n' "$rejected" >&2
    exit 1
  fi
  echo "VM smoke test passed (SSH public-key-only policy verified)."
else
  rc=$?
  # This is an isolated CI guest with disposable credentials. Capture relevant
  # services to diagnose any remaining failure without modifying the VM.
  ssh "${ssh_opts[@]}" "${key_opts[@]}" ci@127.0.0.1 sudo journalctl -b --no-pager -n 120 \
    -u cloud-init-local.service -u cloud-init-network.service -u cloud-init-main.service \
    -u cloud-config.service -u cloud-final.service -u systemd-hostnamed.service \
    -u tailscaled.service -u sshd.service || true
  exit "$rc"
fi
