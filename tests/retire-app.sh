#!/bin/bash
# Runs playbooks/podman_servers/retire-app.yml inside a disposable systemd
# container, against a made-up vaultwarden user whose "NFS shares" are bind
# mounts. What matters most: deleting the user must never delete the files
# behind a mount. Needs podman and the ansible.posix collection; the first run
# builds the image and takes a few minutes.
#
#   bash tests/retire-app.sh
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
posix=$(ansible-galaxy collection list ansible.posix 2>/dev/null | sed -n 's/^# //p' | head -1)
image=localhost/homelab-test-retire-app
box=retire-app-test-$$
trap 'podman rm -f -t 0 "$box" >/dev/null 2>&1 || true' EXIT
passed=0
failed=0

podman build -q -t "$image" - >/dev/null <<'IMAGE'
FROM docker.io/library/ubuntu:26.10
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ansible-core dbus dbus-user-session libpam-systemd nginx-light sudo systemd systemd-sysv uidmap
RUN rm -f /etc/nginx/sites-enabled/* && systemctl enable nginx
CMD ["/sbin/init"]
IMAGE

podman run -d --name "$box" --systemd=always --network none --cap-add SYS_ADMIN \
  --security-opt label=disable --tmpfs /srv \
  -v "$repo/playbooks:/repo/playbooks:ro" \
  -v "$posix/ansible/posix:/usr/share/ansible/collections/ansible_collections/ansible/posix:ro" \
  "$image" >/dev/null
in_box() { podman exec -i "$box" bash -c "$1"; }

ok() { # <description> <command in the container>
  if in_box "$2" >/dev/null 2>&1; then passed=$((passed + 1)); else
    failed=$((failed + 1))
    echo "FAIL $case_name: $1"
  fi
}
run() { # <ansible-playbook options...>: sets $status, keeps the output in $log
  status=0
  log=$(podman exec -e ANSIBLE_LOCALHOST_WARNING=false "$box" ansible-playbook -c local -i /root/hosts.ini \
    /repo/playbooks/podman_servers/retire-app.yml "$@" 2>&1) || status=$?
}
exits() { # <expected status: 0 or fail>
  if { [ "$1" = 0 ] && [ "$status" = 0 ]; } || { [ "$1" = fail ] && [ "$status" != 0 ]; }; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    printf 'FAIL %s: exit status %s, expected %s\n%s\n' "$case_name" "$status" "$1" "$(tail -25 <<<"$log")"
  fi
}
says() { # <text>
  if grep -qF -- "$1" <<<"$log"; then passed=$((passed + 1)); else
    failed=$((failed + 1))
    printf 'FAIL %s: output lacks "%s"\n%s\n' "$case_name" "$1" "$(tail -25 <<<"$log")"
  fi
}

in_box 'until systemctl is-system-running 2>/dev/null | grep -qE "running|degraded"; do sleep 0.2; done'
in_box 'cat >/root/setup.sh' <<'SETUP'
set -e
useradd -m -s /usr/sbin/nologin -u 1006 vaultwarden
useradd -m -s /usr/sbin/nologin -u 1007 vaultwarden2
uid=1006
home=/home/vaultwarden
storage=$home/k8s/storage

mkdir -p /srv/nfs/{backend,database,extra,other}
for share in backend database extra other; do echo precious >/srv/nfs/$share/file; done
mkdir -p $storage/{vaultwarden,database-postgres,extra} /home/vaultwarden2/data
mount --bind /srv/nfs/backend $storage/vaultwarden
mount --bind /srv/nfs/database $storage/database-postgres
mount --bind /srv/nfs/extra $storage/extra # mounted, but not in fstab
mount --bind /srv/nfs/other /home/vaultwarden2/data
cat >>/etc/fstab <<FSTAB
/srv/nfs/backend $storage/vaultwarden none bind 0 0
/srv/nfs/database $storage/database-postgres none bind 0 0
/srv/nfs/other /home/vaultwarden2/data none bind 0 0
FSTAB

# Stands in for the pod: podman would generate this service from the .kube file.
units=$home/.config/systemd/user
mkdir -p $home/.config/containers/systemd $units
echo '[Kube]' >$home/.config/containers/systemd/vaultwarden.kube
printf '[Service]\nExecStart=/usr/bin/sleep infinity\n' >$units/vaultwarden.service
printf '[Service]\nExecStart=/usr/bin/sleep infinity\n' >$units/telegraf.service
chown -R vaultwarden: $home/.config
loginctl enable-linger vaultwarden
systemctl start user@$uid
cd /
as_user() { runuser -u vaultwarden -- env XDG_RUNTIME_DIR=/run/user/$uid "$@"; }
as_user systemctl --user daemon-reload
as_user systemctl --user start vaultwarden telegraf

mkdir -p /etc/nginx/sites-available
for site in vaultwarden other; do
  port=8081; [ $site = other ] || port=8082
  echo "server { listen $port; return 200; }" >/etc/nginx/sites-available/$site.conf
  ln -s ../sites-available/$site.conf /etc/nginx/sites-enabled/$site.conf
done
systemctl restart nginx
SETUP
in_box 'bash /root/setup.sh'
inventory() { # <group vaultwarden runs on>
  in_box "printf '[podman_servers]\nold\n[identity_servers]\nnew\n[vaultwarden:children]\n%s\n[authentik:children]\nidentity_servers\n[netcup:children]\nidentity_servers\n[immich:children]\nidentity_servers\n' $1 >/root/hosts.ini"
}

files_safe() {
  ok "files behind the mounts survive" 'for s in backend database extra other; do grep -qx precious /srv/nfs/$s/file || exit 1; done'
}
untouched() {
  ok "app still runs" 'pgrep -u vaultwarden sleep'
  ok "unit still there" 'test -e /home/vaultwarden/.config/containers/systemd/vaultwarden.kube'
  ok "all shares still mounted" 'test $(findmnt -rn -o TARGET | grep -c "^/home/vaultwarden/") = 3'
  ok "vhost still enabled" 'test -e /etc/nginx/sites-enabled/vaultwarden.conf'
  ok "user still there" 'id vaultwarden'
  files_safe
}

case_name="setup"
untouched

case_name="an app that is not moving"
inventory identity_servers
run -e retire_app=immich
exits fail
says "vaultwarden, authentik, netcup"
untouched

case_name="no app named"
run
exits fail
says "vaultwarden, authentik, netcup"
untouched

case_name="inventory still has the app on this server"
inventory podman_servers
run -e retire_app=vaultwarden
exits fail
says "still belongs to the group vaultwarden"
untouched

case_name="purge while the app runs"
inventory identity_servers
run -e retire_app=vaultwarden --tags purge
exits fail
untouched

case_name="retire"
run -e retire_app=vaultwarden
exits 0
ok "no process of the user left" '! pgrep -u vaultwarden'
ok "unit removed" 'test ! -e /home/vaultwarden/.config/containers/systemd/vaultwarden.kube'
ok "does not start at boot" 'test ! -e /var/lib/systemd/linger/vaultwarden'
ok "nothing mounted under the home" '! findmnt -rn -o TARGET | grep "^/home/vaultwarden/"'
ok "fstab lines gone" '! grep "/home/vaultwarden/" /etc/fstab'
ok "vhost disabled" 'test ! -L /etc/nginx/sites-enabled/vaultwarden.conf'
ok "vhost file kept" 'test -e /etc/nginx/sites-available/vaultwarden.conf'
ok "nginx reloaded" 'for i in $(seq 25); do (exec 3<>/dev/tcp/127.0.0.1/8082) 2>/dev/null || exit 0; sleep 0.2; done; exit 1'
ok "user kept" 'id vaultwarden'
ok "other user keeps its mount" 'findmnt /home/vaultwarden2/data && grep -q "/home/vaultwarden2/data" /etc/fstab'
ok "other vhost still served" 'exec 3<>/dev/tcp/127.0.0.1/8081'
files_safe

case_name="retire again"
run -e retire_app=vaultwarden
exits 0
says "changed=0"
files_safe

case_name="purge with a share mounted"
in_box 'mkdir -p /home/vaultwarden/k8s/storage/vaultwarden && mount --bind /srv/nfs/backend /home/vaultwarden/k8s/storage/vaultwarden'
run -e retire_app=vaultwarden --tags purge
exits fail
says "/home/vaultwarden/k8s/storage/vaultwarden"
ok "user kept" 'id vaultwarden'
ok "home kept" 'test -e /home/vaultwarden/.config'
files_safe

case_name="purge with the unit still there"
in_box 'umount /home/vaultwarden/k8s/storage/vaultwarden; touch /home/vaultwarden/.config/containers/systemd/vaultwarden.kube'
run -e retire_app=vaultwarden --tags purge
exits fail
ok "user kept" 'id vaultwarden'
in_box 'rm /home/vaultwarden/.config/containers/systemd/vaultwarden.kube'

case_name="purge"
run -e retire_app=vaultwarden --tags purge
exits 0
ok "user gone" '! id vaultwarden'
ok "home gone" 'test ! -e /home/vaultwarden'
ok "subordinate ranges gone" '! grep "^vaultwarden:" /etc/subuid /etc/subgid'
ok "vhost file gone" 'test ! -e /etc/nginx/sites-available/vaultwarden.conf'
ok "other user kept" 'id vaultwarden2 && grep -q "^vaultwarden2:" /etc/subuid && test -e /home/vaultwarden2/data/file'
files_safe

case_name="purge again"
run -e retire_app=vaultwarden --tags purge
exits 0
says "changed=0"

echo "$passed of $((passed + failed)) passed"
[ "$failed" = 0 ]
