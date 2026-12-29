#!/bin/bash
# Runs inside the test VM after network.sh, with the repository's
# playbooks/proxmox_servers in /root/playbooks. See run.sh.
#
#   check.sh filter|rollback|builder|builder-rollback
set -uo pipefail
cd /root/playbooks
export ANSIBLE_HOST_KEY_CHECKING=False ANSIBLE_FORCE_COLOR=0 ANSIBLE_NOCOLOR=1 ANSIBLE_PIPELINING=1 PYTHON_COLORS=0
passed=0; total=0
check() { # <what> <expected> <got>
  total=$((total + 1))
  if [ "$2" = "$3" ]; then passed=$((passed + 1)); else echo "FAIL $1: expected \"$2\", got \"$3\""; fi
}
cat >/root/hosts.yml <<'I'
all:
  vars:
    ansible_user: root
    ansible_python_interpreter: /usr/bin/python3
    lan_subnet: 10.1.0.0/24
    podman_server_lan_address: 10.1.0.200
    identity_server_lan_address: 10.1.0.145
    image_builder_lan_address: 10.1.0.27
    dns_server_lan_address: 10.1.0.251
    storage_network: { bridge: vmbr1 }
    storage_nfs_server: 10.2.0.2
    storage_nfs_client: 10.2.0.3
    proxmox_vmids: { podman_server: 109, podman_image_builder: 111 }
    proxmox_firewall_rollback_seconds: 300
  children:
    proxmox_servers: { hosts: { pve: { ansible_host: 10.1.0.1 } } }
    podman_servers: { hosts: { podman: { ansible_host: 10.1.0.200 } } }
    podman_image_builder_servers: { hosts: { builder: { ansible_host: 10.1.0.27 } } }
I
play() { # <log> <arguments...>: from the LAN client, like the desktop
  local log=/root/$1.log; shift
  ip netns exec client ansible-playbook -i /root/hosts.yml vm-address-filter.yml "$@" >"$log" 2>&1 </dev/null
}
state() { # [vmid]
  echo "$(qm config "${1:-109}" | grep -c firewall=1) $([ -f "/etc/pve/firewall/${1:-109}.fw" ] && echo file || echo none)"
}
probe() { ip netns exec "$1" python3 files/arp-probe.py "${@:2}" </dev/null; }
ask() { ip netns exec "$1" socat -T1 - "TCP:$2,connect-timeout=2" </dev/null 2>/dev/null; }
first() { python3 /root/attack.py "$@" 2>/dev/null </dev/null | awk 'END { print $1 }'; }

# A connection that has to survive everything below.
mkfifo /root/in; : >/root/out
ip netns exec podman socat TCP-LISTEN:7000,reuseaddr EXEC:cat </dev/null >/dev/null 2>&1 &
sleep 0.5
ip netns exec client socat - TCP:10.1.0.200:7000 </root/in >/root/out 2>/dev/null &
exec 9>/root/in; echo one >&9

case $1 in
rollback)

# ── An address podman-server does not use: stop before changing anything ─────
play wrong -e podman_server_lan_address=10.1.0.201; check "wrong address refused" 2 $?
check "nothing changed" "0 none" "$(state)"

# ── A check fails behind the filter: the timer undoes the change ─────────────
play broken -e '{"proxmox_firewall_rollback_seconds": 20, "address_filter_vms": [
  {"name": "podman-server", "vmid": 109, "guest": "podman", "ports": [22, 443], "reaches": [], "networks": [
    {"bridge": "vmbr0", "address": "10.1.0.200", "broadcast": "10.1.0.255", "probe": "10.1.0.99"},
    {"bridge": "vmbr1", "address": "10.2.0.3", "probe": "10.2.0.2"}]}]}'
check "failed check reported" 2 $?
check "filter in place until the timer fires" "2 file" "$(state)"
play early; check "refused while a rollback is pending" 2 $?
for ((i = 0; i < 40; i++)); do [ "$(state)" = "0 none" ] && break; sleep 1; done
check "undone by the timer" "0 none" "$(state)"
for ((i = 0; i < 20; i++)); do systemctl is-active -q pve-address-filter-rollback.timer pve-address-filter-rollback.service || break; sleep 0.5; done
check "reachable after the rollback" "podman 10.1.0.50" "$(ask client 10.1.0.200:443)"

# ── The timer fires just before it is disarmed: that is not a success ────────
( until grep -qs 'TASK \[Disarm' /root/late.log; do sleep 0.1; done
  systemctl start pve-address-filter-rollback.service ) </dev/null >/dev/null 2>&1 &
play late; check "undone during the run, reported as failed" 2 $?
for ((i = 0; i < 20; i++)); do [ "$(state)" = "0 none" ] && break; sleep 0.5; done
check "undone completely" "0 none" "$(state)"
;;

# ── The image builder, while it is up ────────────────────────────────────────
builder)
touch /run/builder-on
check "foreign ARP before" "own answered, foreign answered" "$(probe builder eth0 10.1.0.27 10.1.0.145)"
check "takeover by ARP before" builder "$(first arp builder)"
check "takeover by MAC before" builder "$(first mac builder)"

play real; check "playbook succeeds" 0 $?
check "podman-server filtered" "2 file" "$(state)"
check "image builder filtered" "1 file" "$(state 111)"
check "timer disarmed" inactive "$(systemctl is-active pve-address-filter-rollback.timer)"
play again; check "second run succeeds" 0 $?
check "second run changes nothing" 1 "$(grep -c 'pve .*changed=0 ' /root/again.log)"

check "foreign ARP" "own answered, foreign silent" "$(probe builder eth0 10.1.0.27 10.1.0.145)"
check "takeover by ARP" identity "$(first arp builder)"
check "takeover by MAC" identity "$(first mac builder)"
check "LAN to the image builder" "builder 10.1.0.50" "$(ask client 10.1.0.27:443)"
check "image builder to the DNS server" "dns 10.1.0.27" "$(ask builder 10.1.0.251:53)"
check "image builder to podman-server" "podman 10.1.0.27" "$(ask builder 10.1.0.200:443)"

# Powered off again, as on most of the day: the filter stays.
rm /run/builder-on
play off; check "run with the image builder off succeeds" 0 $?
check "filter stays while it is off" "1 file" "$(state 111)"
;;

# ── A check fails behind the image builder's filter: only that one is undone ─
builder-rollback)
touch /run/builder-on
play wrong -e image_builder_lan_address=10.1.0.28; check "wrong address refused" 2 $?
check "image builder unchanged" "0 none" "$(state 111)"
check "podman-server filtered" "2 file" "$(state)"
play broken -e '{"proxmox_firewall_rollback_seconds": 20, "address_filter_vms": [
  {"name": "podman-image-builder", "vmid": 111, "guest": "builder", "ports": [22], "reaches": [], "networks": [
    {"bridge": "vmbr0", "address": "10.1.0.27", "broadcast": "10.1.0.255", "probe": "10.1.0.99"}]}]}'
check "failed check reported" 2 $?
check "filter in place until the timer fires" "1 file" "$(state 111)"
for ((i = 0; i < 40; i++)); do [ "$(state 111)" = "0 none" ] && break; sleep 1; done
check "undone by the timer" "0 none" "$(state 111)"
check "podman-server still filtered" "2 file" "$(state)"
check "image builder reachable after the rollback" "builder 10.1.0.50" "$(ask client 10.1.0.27:443)"
;;

filter)

# ── Before ───────────────────────────────────────────────────────────────────
check "foreign ARP on the LAN before" "own answered, foreign answered" "$(probe podman eth0 10.1.0.200 10.1.0.145)"
check "foreign ARP on the storage network before" "own answered, foreign answered" "$(probe podman ens19 10.2.0.3 10.2.0.2)"
check "takeover by ARP before" podman "$(first arp podman)"
check "takeover by MAC before" podman "$(first mac podman)"

# ── The real thing ───────────────────────────────────────────────────────────
play real; check "playbook succeeds" 0 $?
check "filter in place" "2 file" "$(state)"
check "image builder is off: left alone" "0 none" "$(state 111)"
check "image builder is off: said so" 1 "$(grep -c 'podman-image-builder is switched off' /root/real.log)"
check "timer disarmed" inactive "$(systemctl is-active pve-address-filter-rollback.timer)"
play again; check "second run succeeds" 0 $?
check "second run changes nothing" 1 "$(grep -c 'pve .*changed=0 ' /root/again.log)"

check "foreign ARP on the LAN" "own answered, foreign silent" "$(probe podman eth0 10.1.0.200 10.1.0.145)"
check "foreign ARP on the storage network" "own answered, foreign silent" "$(probe podman ens19 10.2.0.3 10.2.0.2)"
check "takeover by ARP" identity "$(first arp podman)"
check "takeover by MAC" identity "$(first mac podman)"
ip -n podman addr add 10.2.0.9/32 dev ens19
check "foreign address on the storage network" "" "$(ip netns exec podman socat -T1 - TCP:10.2.0.2:2049,bind=10.2.0.9,connect-timeout=2 </dev/null 2>/dev/null)"
ip -n podman addr del 10.2.0.9/32 dev ens19

# ── What has to keep working ─────────────────────────────────────────────────
check "LAN to podman-server" "podman 10.1.0.50" "$(ask client 10.1.0.200:443)"
check "podman-server to identity-server" "identity 10.1.0.200" "$(ask podman 10.1.0.145:443)"
check "podman-server to its storage" "nfs 10.2.0.3" "$(ask podman 10.2.0.2:2049)"
check "LAN to identity-server" "identity 10.1.0.50" "$(ask client 10.1.0.145:443)"
for target in 10.1.0.255 255.255.255.255 224.0.0.251; do
  : >/root/udp
  ip netns exec podman socat -u UDP-RECV:5353,reuseaddr,ip-add-membership=224.0.0.251:eth0 CREATE:/root/udp </dev/null &
  sleep 0.5
  echo hello | ip netns exec client socat -u - "UDP-DATAGRAM:$target:5353,broadcast,so-bindtodevice=eth0"
  sleep 0.3
  kill $!; wait $! 2>/dev/null
  check "LAN $target to podman-server" hello "$(cat /root/udp)"
done
;;
esac
echo two >&9; sleep 0.5
check "connection open since before the change" "one two" "$(xargs </root/out)"
exec 9>&-

echo "$1: $passed of $total passed"
[ "$passed" = "$total" ]
