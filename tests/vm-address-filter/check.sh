#!/bin/bash
# Runs inside the test VM after network.sh, with the repository's
# playbooks/proxmox_servers in /root/playbooks. See run.sh.
#
#   check.sh filter|rollback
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
    LAN_SUBNET: 10.1.0.0/24
    PODMAN_SERVER_LAN_ADDRESS: 10.1.0.200
    IDENTITY_SERVER_LAN_ADDRESS: 10.1.0.145
    STORAGE_NETWORK: { bridge: vmbr1 }
    STORAGE_NFS_SERVER: 10.2.0.2
    STORAGE_NFS_CLIENT: 10.2.0.3
    PROXMOX_VMIDS: { podman_server: 109 }
    proxmox_firewall_rollback_seconds: 300
  children:
    proxmox_servers: { hosts: { pve: { ansible_host: 10.1.0.1 } } }
    podman_servers: { hosts: { podman: { ansible_host: 10.1.0.200 } } }
I
play() { # <log> <arguments...>: from the LAN client, like the desktop
  local log=/root/$1.log; shift
  ip netns exec client ansible-playbook -i /root/hosts.yml vm-address-filter.yml "$@" >"$log" 2>&1 </dev/null
}
state() { echo "$(qm config 109 | grep -c firewall=1) $([ -f /etc/pve/firewall/109.fw ] && echo file || echo none)"; }
probe() { ip netns exec podman python3 files/arp-probe.py "$@" </dev/null; }
ask() { ip netns exec "$1" socat -T1 - "TCP:$2,connect-timeout=2" </dev/null 2>/dev/null; }
first() { python3 /root/attack.py "$1" 2>/dev/null </dev/null | awk 'END { print $1 }'; }

# A connection that has to survive everything below.
mkfifo /root/in; : >/root/out
ip netns exec podman socat TCP-LISTEN:7000,reuseaddr EXEC:cat </dev/null >/dev/null 2>&1 &
sleep 0.5
ip netns exec client socat - TCP:10.1.0.200:7000 </root/in >/root/out 2>/dev/null &
exec 9>/root/in; echo one >&9

if [ "$1" = rollback ]; then

# ── An address podman-server does not use: stop before changing anything ─────
play wrong -e PODMAN_SERVER_LAN_ADDRESS=10.1.0.201; check "wrong address refused" 2 $?
check "nothing changed" "0 none" "$(state)"

# ── A check fails behind the filter: the timer undoes the change ─────────────
play broken -e '{"proxmox_firewall_rollback_seconds": 20, "address_filter_networks": [
  {"bridge": "vmbr0", "address": "10.1.0.200", "broadcast": "10.1.0.255", "probe": "10.1.0.99"},
  {"bridge": "vmbr1", "address": "10.2.0.3", "probe": "10.2.0.2"}]}'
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

else

# ── Before ───────────────────────────────────────────────────────────────────
check "foreign ARP on the LAN before" "own answered, foreign answered" "$(probe eth0 10.1.0.200 10.1.0.145)"
check "foreign ARP on the storage network before" "own answered, foreign answered" "$(probe ens19 10.2.0.3 10.2.0.2)"
check "takeover by ARP before" podman "$(first arp)"
check "takeover by MAC before" podman "$(first mac)"

# ── The real thing ───────────────────────────────────────────────────────────
play real; check "playbook succeeds" 0 $?
check "filter in place" "2 file" "$(state)"
check "timer disarmed" inactive "$(systemctl is-active pve-address-filter-rollback.timer)"
play again; check "second run succeeds" 0 $?
check "second run changes nothing" 1 "$(grep -c 'pve .*changed=0 ' /root/again.log)"

check "foreign ARP on the LAN" "own answered, foreign silent" "$(probe eth0 10.1.0.200 10.1.0.145)"
check "foreign ARP on the storage network" "own answered, foreign silent" "$(probe ens19 10.2.0.3 10.2.0.2)"
check "takeover by ARP" identity "$(first arp)"
check "takeover by MAC" identity "$(first mac)"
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

fi
echo two >&9; sleep 0.5
check "connection open since before the change" "one two" "$(xargs </root/out)"
exec 9>&-

echo "$1: $passed of $total passed"
[ "$passed" = "$total" ]
