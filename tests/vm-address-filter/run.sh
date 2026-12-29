#!/bin/bash
# Checks playbooks/proxmox_servers/vm-address-filter.yml against the real
# pve-firewall: a throwaway VM with Proxmox's packages and a small copy of the
# homelab's network. Root on podman-server and on the image builder tries to take
# over identity-server's address, before and after the playbook.
#
# Needs podman and /dev/kvm. The first run downloads Debian and the Proxmox
# packages (about 2.5 GB in ~/.cache/homelab-tests, takes some minutes); later
# runs start from that disk. Delete the directory to update them.
#
#   bash tests/vm-address-filter/run.sh [filter|rollback|builder|builder-rollback]...
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cache=${XDG_CACHE_HOME:-$HOME/.cache}/homelab-tests/pve-lab
image=localhost/homelab-test-pve-lab
name=pve-lab-$$
mkdir -p "$cache"
trap 'podman rm -f -t 0 "$name" >/dev/null 2>&1 || true' EXIT

[ -f "$cache/key" ] || ssh-keygen -q -t ed25519 -N "" -C pve-lab -f "$cache/key"
podman image exists $image || podman build -q -t $image - >/dev/null <<'F'
FROM docker.io/library/debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils curl ca-certificates >/dev/null
F

memory=2048
vm() { ssh -q -i "$cache/key" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o ConnectTimeout=5 -o BatchMode=yes root@127.0.0.1 "$@"; }
boot() { # <command before> <disk> [qemu arguments]
  podman run -d --name "$name" --device /dev/kvm -p 127.0.0.1::2299 -v "$cache:/lab" --security-opt label=disable $image \
    bash -c "cd /lab; $1; exec qemu-system-x86_64 -enable-kvm -cpu host -m $memory -smp 4 -nographic \
      -nic user,model=virtio,hostfwd=tcp:0.0.0.0:2299-:22 -drive file=$2,if=virtio ${*:3}" >/dev/null
  port=$(podman port "$name" 2299 | cut -d: -f2)
  for ((i = 0; i < 120; i++)); do vm true </dev/null && return; sleep 0.5; done
  echo "The test VM does not start" >&2; exit 1
}

if [ ! -f "$cache/prepared.qcow2" ]; then
  echo "Preparing the test VM, once" >&2
  boot "curl -fsSL -o base.qcow2 https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2
    qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 new.qcow2 12G
    printf '#cloud-config\ndisable_root: false\nusers:\n  - name: root\n    ssh_authorized_keys: [\"%s\"]\n' \"\$(cat key.pub)\" >user-data
    echo 'instance-id: lab' >meta-data; cloud-localds seed.img user-data meta-data" \
    new.qcow2 -drive file=seed.img,if=virtio,format=raw
  vm bash -s <"$here/prepare.sh" >"$cache/prepare.log" 2>&1 || { tail -20 "$cache/prepare.log" >&2; exit 1; }
  vm poweroff </dev/null || true
  podman wait "$name" >/dev/null; podman rm "$name" >/dev/null
  mv "$cache/new.qcow2" "$cache/prepared.qcow2"
fi

# One VM per part, side by side, each with less memory than the preparation needs.
# Their changes go to a disk inside the container.
memory=1280
part() { # <part>
  name=$name-$1
  trap 'podman rm -f -t 0 "$name" >/dev/null 2>&1 || true' EXIT
  boot "qemu-img create -q -f qcow2 -b /lab/prepared.qcow2 -F qcow2 /run.qcow2" /run.qcow2
  vm 'for i in $(seq 60); do systemctl is-active -q pve-cluster && break; sleep 0.5; done; mkdir -p /root/playbooks' </dev/null
  tar -C "$repo/playbooks/proxmox_servers" -c . | vm tar -x -C /root/playbooks
  tar -C "$here" -c attack.py network.sh check.sh | vm tar -x -C /root
  vm 'bash /root/network.sh >/root/network.log 2>&1 </dev/null || { cat /root/network.log; exit 1; }' </dev/null
  if ! vm "bash /root/check.sh $1" </dev/null; then
    [ -z "${KEEP_LOGS:-}" ] || vm 'tail -n 40 /root/*.log' </dev/null
    return 1
  fi
}
status=0
jobs=()
[ $# -gt 0 ] || set -- filter rollback builder builder-rollback
for part in "$@"; do
  (part "$part") & jobs+=($!)
done
for job in "${jobs[@]}"; do wait "$job" || status=1; done
exit $status
