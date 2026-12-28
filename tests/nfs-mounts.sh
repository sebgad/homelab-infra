#!/usr/bin/env bash
# Checks that roles/storage/nfs stops the run when a share is not mounted. Runs
# the role as it is in a disposable systemd container. There is no NFS server: a
# stand-in for mount.nfs mounts an empty tmpfs under the share's name if the share
# is listed in /root/exports, refuses it if not, and hangs for one called "hang".
# Needs podman and the ansible.posix collection; the first run builds the image
# and takes a few minutes.
#
#   bash tests/nfs-mounts.sh
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
posix=$(cd "$repo" && ansible-galaxy collection list ansible.posix 2>/dev/null | sed -n 's/^# //p' | head -1)
image=localhost/homelab-test-nfs-mounts
box=nfs-mounts-test-$$
trap 'podman rm -f -t 0 "$box" >/dev/null 2>&1 || true' EXIT
passed=0; total=0

podman build -q -t "$image" - >/dev/null <<'IMAGE'
FROM docker.io/library/ubuntu:26.10
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ansible-core dbus nfs-common python3-apt systemd systemd-sysv
CMD ["/sbin/init"]
IMAGE
podman run -d --name "$box" --systemd=always --network none --cap-add SYS_ADMIN \
  --security-opt label=disable \
  -v "$repo/roles/storage/nfs:/root/roles/nfs:ro" \
  -v "$posix/ansible/posix:/usr/share/ansible/collections/ansible_collections/ansible/posix:ro" \
  "$image" >/dev/null
in_box() { podman exec -i "$box" bash -c "$1"; }

in_box 'until systemctl is-system-running 2>/dev/null | grep -qE "running|degraded"; do sleep 0.2; done
mkdir -p /etc/modprobe.d'
# shellcheck disable=SC2016 # expanded in the container
in_box 'cat >/root/mount.nfs && chmod 755 /root/mount.nfs && ln -sf /root/mount.nfs "$(command -v mount.nfs)"' <<'STUB'
#!/bin/sh
case $1 in */hang) sleep 60 ;; esac
grep -qxF "$1" /root/exports || { echo "mount.nfs: access denied by server while mounting $1" >&2; exit 32; }
exec mount -i -t tmpfs "$1" "$2"
STUB
in_box 'cat >/root/play.yml' <<'PLAY'
- hosts: localhost
  connection: local
  gather_facts: true
  vars:
    podman_user_uid: 0
    podman_subuid_start: 1
    nfs_default_server: 10.0.0.1
    nfs_mount_timeout: 3
  roles: [nfs]
  tasks:
    - name: Whatever comes after the storage
      ansible.builtin.debug:
        msg: THE RUN WENT ON
PLAY

exports() { printf '10.0.0.1:/pool/%s\n' "$@" | in_box 'cat >/root/exports'; }
run() { # <share,share> [arguments...]: sets $status and $log
  local datasets
  datasets=$(sed 's/[^,]*/"&": {"zfs": {"dataset": "pool\/&"}, "nfs": {"client_mount_point": "\/srv\/&"}}/g' <<<"$1")
  status=0
  log=$(podman exec -w /root "$box" ansible-playbook play.yml -e "{\"datasets\": {$datasets}}" "${@:2}" 2>&1) || status=1
}
check() { # <what> <expected> <got>
  total=$((total + 1))
  if [ "$2" = "$3" ]; then passed=$((passed + 1)); else
    printf 'FAILED: %s\n  expected: %s\n  got:      %s\n%s\n' "$1" "$2" "$3" "$(grep -E "^(fatal|failed|ok=)|ERROR" <<<"$log" | cut -c1-300)"
  fi
}
went_on() { grep -c 'THE RUN WENT ON' <<<"$log" || true; }
names() { grep -cF -- "$1" <<<"$log" >/dev/null && echo yes || echo no; }
mounted() { in_box 'findmnt -rn -t tmpfs -o TARGET,SOURCE | grep "^/srv/" | sort | xargs'; }

exports a b
run a,b
check "two good shares" "0 1" "$status $(went_on)"
check "both are mounted" "/srv/a 10.0.0.1:/pool/a /srv/b 10.0.0.1:/pool/b" "$(mounted)"
run a,b
check "a second run" "0 1" "$status $(went_on)"
check "changes no mount" "/srv/a 10.0.0.1:/pool/a /srv/b 10.0.0.1:/pool/b" "$(mounted)"

in_box 'umount /srv/a' || true
run a,b
check "a share that dropped out, fstab unchanged" "0 1" "$status $(went_on)"
check "is mounted again" "/srv/a 10.0.0.1:/pool/a /srv/b 10.0.0.1:/pool/b" "$(mounted)"

run a,b,new --check
check "--check with a share that is not there yet" "0 1" "$status $(went_on)"

run a,refused,b
check "a refused share stops the run" "1 0" "$status $(went_on)"
check "and is named" yes "$(names 'access denied by server while mounting 10.0.0.1:/pool/refused')"

in_box 'umount /srv/a' || true
run refused,a
check "the shares after it are still mounted" "1 /srv/a 10.0.0.1:/pool/a /srv/b 10.0.0.1:/pool/b" "$status $(mounted)"

SECONDS=0
run a,hang
check "a server that does not answer stops the run" "1 0" "$status $(went_on)"
check "within the time limit" yes "$([ $SECONDS -lt 30 ] && echo yes || echo "${SECONDS}s")"

in_box 'mkdir -p /srv/c && mount -i -t tmpfs 10.0.0.1:/pool/other /srv/c'
exports a b c
run a,c
check "another dataset in its place stops the run" "1 0" "$status $(went_on)"
check "and both are named" yes "$(names '/srv/c should be mounted from pool/c, but it is mounted from 10.0.0.1:/pool/other')"

echo "$passed of $total passed"
[ "$passed" = "$total" ]
