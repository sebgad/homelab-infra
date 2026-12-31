#!/bin/bash
# Checks the script that reboots the VMs together, playbooks/proxmox_servers/
# templates/reboot-vms.sh.j2: the order, and that nothing is stopped or left off
# that should not be. Stand-ins for qm and sendmail, no VM is touched. The settings
# are the real ones from the playbook, with short timeouts. Needs ansible.
#
#   bash tests/reboot-vms.sh
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The playbook's own vars, rendered with made-up addresses and VM IDs.
cat >"$work/render.yml" <<R
- hosts: localhost
  gather_facts: no
  vars:
    proxmox_vmids: { dns_server: 1, nfs_server: 2, identity_server: 3, podman_server: 4, podman_image_builder: 9 }
    internal_root_domain: int.test
    storage_nfs_client: 192.0.2.3
    identity_nfs_client: 198.51.100.3
  tasks:
    - ansible.builtin.include_vars: { file: "$work/vars.yml" }
    - ansible.builtin.template: { src: "$PWD/playbooks/proxmox_servers/templates/reboot-vms.sh.j2", dest: "$work/reboot-vms", mode: "0755" }
R
python3 - playbooks/proxmox_servers/reboot-vms.yml "$work/vars.yml" <<'P'
import sys, yaml
play = yaml.safe_load(open(sys.argv[1]))[0]
short = {"reboot_vms_busy_timeout": 1, "reboot_vms_ready_timeout": 1, "reboot_vms_poll": 0.2}
yaml.safe_dump(play["vars"] | short, open(sys.argv[2], "w"))
P
ansible-playbook -i localhost, -c local "$work/render.yml" >"$work/render.log" 2>&1 </dev/null \
  || { cat "$work/render.log"; exit 1; }
bash -n "$work/reboot-vms"

# A VM is a directory entry: <id>.on, and flags that change how it behaves.
mkdir "$work/bin"
cat >"$work/bin/qm" <<'Q'
#!/bin/bash
cd "$STATE" || exit 9
answer() { printf '{\n   "exitcode" : %s,\n   "exited" : 1\n}\n' "$1"; }
case "$1" in
  status) if [ -e "$2.on" ]; then echo "status: running"; else echo "status: stopped"; fi ;;
  config) echo "name: vm$2"; [ ! -e "$2.locked" ] || echo "lock: backup" ;;
  start) echo "start $2" >>log; touch "$2.on"; [ ! -e "$2.breaks" ] || touch "$2.notready" ;;
  shutdown) echo "stop $2" >>log; [ ! -e "$2.stuck" ] || exit 255; rm -f "$2.on" "$2.flag" ;;
  guest)
    id=$3; cmd=${!#}
    [ -e "$id.on" ] && [ ! -e "$id.mute" ] || { echo "QEMU guest agent is not running" >&2; exit 255; }
    case "$cmd" in
      *reboot-required*) if [ -e "$id.flag" ]; then answer 0; else answer 1; fi ;;
      *apt-daily*) if [ -e "$id.busy" ]; then answer 0; else answer 1; fi ;;
      *) if [ -e "$id.notready" ]; then answer 1; else answer 0; fi ;;
    esac ;;
esac
Q
cat >"$work/bin/sendmail" <<'M'
#!/bin/bash
cat >"$STATE/mail"
M
chmod +x "$work"/bin/*

passed=0; total=0
all="stop 4 stop 3 stop 2 stop 1 start 1 start 2 start 3 start 4"

check() { # <description> <exit code> <what qm did> <VMs on afterwards> <flags> [argument]
  local dir id rc=0 did on mailed=no want=no
  dir=$(mktemp -d -p "$work"); total=$((total + 1))
  touch "$dir"/{1,2,3,4}.on
  for flag in $5; do case $flag in *.off) rm "$dir/${flag%.off}.on" ;; *) touch "$dir/$flag" ;; esac; done
  STATE=$dir REBOOT_VMS_LOCK=$dir/lock PATH=$work/bin:$PATH "$work/reboot-vms" "${@:6}" >"$dir/out" 2>&1 || rc=$?
  touch "$dir/log"
  did=$(xargs <"$dir/log")
  on=""
  for id in 1 2 3 4; do [ ! -e "$dir/$id.on" ] || on+="${on:+ }$id"; done
  [ ! -e "$dir/mail" ] || mailed=yes
  if [ "$2" = 1 ] && [ "${6:-}" != --dry-run ]; then want=yes; fi
  if [ "$rc" = "$2" ] && [ "$did" = "$3" ] && [ "$on" = "$4" ] && [ "$mailed" = "$want" ]; then
    passed=$((passed + 1))
  else
    echo "FAILED $1: exit $rc, did \"$did\", on \"$on\", mail $mailed"; sed 's/^/    /' "$dir/out"
  fi
}

check "none needs it" 0 "" "1 2 3 4" ""
check "one needs it" 0 "$all" "1 2 3 4" "1.flag"
check "all need it" 0 "$all" "1 2 3 4" "1.flag 2.flag 3.flag 4.flag"
check "forced" 0 "$all" "1 2 3 4" "" --force
check "dry run" 0 "" "1 2 3 4" "2.flag" --dry-run
check "dry run with a failing check" 1 "" "1 2 3 4" "2.flag 2.notready" --dry-run
check "unknown argument" 2 "" "1 2 3 4" "2.flag" --dryrun
check "an upgrade does not finish" 1 "" "1 2 3 4" "2.flag 3.busy"
check "a VM is off" 1 "" "1 2 4" "2.flag 3.off"
check "a VM is locked" 1 "" "1 2 3 4" "2.flag 4.locked"
check "an agent does not answer" 1 "" "1 2 3 4" "2.flag 4.mute"
check "nfs-server is not healthy" 1 "" "1 2 3 4" "2.flag 2.notready"
check "the image builder runs" 1 "" "1 2 3 4" "2.flag 9.on"
check "podman-server does not stop" 1 "stop 4" "1 2 3 4" "2.flag 4.stuck"
check "identity-server does not stop" 1 "stop 4 stop 3 start 4" "1 2 3 4" "2.flag 3.stuck"
check "nfs-server does not come back" 1 "stop 4 stop 3 stop 2 stop 1 start 1 start 2" "1 2" "4.flag 2.breaks"
check "dns-server does not come back" 1 "$all" "1 2 3 4" "4.flag 1.breaks"

echo "$passed of $total passed"
[ "$passed" = "$total" ]
