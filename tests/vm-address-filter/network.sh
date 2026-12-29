#!/bin/bash
# Runs inside the test VM: builds a small copy of the homelab's network around
# the real pve-firewall. Each "VM" is a network namespace on a tapXiY interface.
#
#   vmbr0 10.1.0.0/24  pve .1, builder .27, client .50 (LAN), identity .145,
#                      podman .200, nfs .233, dns .251
#   vmbr1 10.2.0.0/24  pve .1, nfs .2, podman .3
set -euo pipefail
modprobe -a br_netfilter ebtables ebtable_filter ip_set
key=/root/.ssh/id_ed25519
[ -f $key ] || ssh-keygen -q -t ed25519 -N "" -f $key
grep -qf $key.pub /root/.ssh/authorized_keys || cat $key.pub >>/root/.ssh/authorized_keys
mkdir -p /run/sshd

for bridge in "vmbr0 10.1.0.1/24" "vmbr1 10.2.0.1/24"; do
  set -- $bridge
  ip link add "$1" type bridge forward_delay 0
  ip addr add "$2" dev "$1"
  ip link set "$1" up
done

# join <namespace> <interface inside> <interface outside> <bridge> <mac> <address>
join() {
  ip netns add "$1" 2>/dev/null || true
  ip link add "$3" type veth peer name "$2" netns "$1" address "$5"
  ip -n "$1" addr add "$6" brd + dev "$2"
  ip -n "$1" link set lo up
  ip -n "$1" link set "$2" up
  ip link set "$3" master "$4" up
}
join client   eth0  lan0     vmbr0 02:00:00:00:00:50 10.1.0.50/24
join identity eth0  tap112i0 vmbr0 bc:24:11:00:01:12 10.1.0.145/24
join podman   eth0  tap109i0 vmbr0 bc:24:11:00:01:09 10.1.0.200/24
join podman   ens19 tap109i1 vmbr1 bc:24:11:00:02:09 10.2.0.3/24
join builder  eth0  tap111i0 vmbr0 bc:24:11:00:01:11 10.1.0.27/24
join dns      eth0  tap110i0 vmbr0 bc:24:11:00:01:10 10.1.0.251/24
join nfs      eth0  tap105i0 vmbr0 bc:24:11:00:01:05 10.1.0.233/24
join nfs      ens19 tap105i1 vmbr1 bc:24:11:00:02:05 10.2.0.2/24

serve() { # <namespace> <port>: answers with the namespace and the caller's address
  ip netns exec "$1" setsid socat "TCP-LISTEN:$2,fork,reuseaddr" "SYSTEM:echo $1 \$SOCAT_PEERADDR" >/dev/null 2>&1 </dev/null &
}
serve identity 443; serve podman 443; serve nfs 2049; serve dns 53; serve builder 443
ip netns exec podman /usr/sbin/sshd -o ListenAddress=10.1.0.200 -o PidFile=/run/sshd-podman.pid
ip netns exec builder /usr/sbin/sshd -o ListenAddress=10.1.0.27 -o PidFile=/run/sshd-builder.pid

mkdir -p /etc/pve/firewall /etc/pve/nodes/pve/qemu-server
cat >/etc/pve/firewall/cluster.fw <<'C'
[OPTIONS]
enable: 1
policy_in: ACCEPT
C
cat >/etc/pve/qemu-server/109.conf <<'C'
memory: 512
name: podman-server
net0: virtio=BC:24:11:00:01:09,bridge=vmbr0
net1: virtio=BC:24:11:00:02:09,bridge=vmbr1
C
cat >/etc/pve/qemu-server/111.conf <<'C'
memory: 512
name: podman-image-builder
net0: virtio=BC:24:11:00:01:11,bridge=vmbr0
C

# The VMs do not run, so qm only writes the configuration. Replug the interface
# the way Proxmox does for a running VM (PVE::QemuServer::vmconfig_update_net).
# podman-server counts as running, the image builder once /run/builder-on exists.
if [ ! -e /usr/sbin/qm.real ]; then
  mv /usr/sbin/qm /usr/sbin/qm.real
  cat >/usr/sbin/qm <<'Q'
#!/bin/bash
if [ "$1" = status ] && { [ "$2" = 109 ] || [ -e /run/builder-on ]; }; then echo "status: running"; exit; fi
/usr/sbin/qm.real "$@" || exit
[ "$1" = set ] || exit 0
for ((i = 3; i < $#; i++)); do
  [[ ${!i} =~ ^--?net([0-9]+)$ ]] || continue
  next=$((i + 1)); value=${!next}; tap=tap$2i${BASH_REMATCH[1]}
  bridge=$(sed -E 's/.*bridge=([^,]+).*/\1/' <<<"$value")
  [[ $value == *firewall=1* ]] && firewall=1 || firewall=0
  perl -MPVE::Network -e 'PVE::Network::tap_unplug($ARGV[0]); PVE::Network::tap_plug($ARGV[0], $ARGV[1], undef, $ARGV[2])' \
    "$tap" "$bridge" "$firewall" || exit
done
Q
  chmod +x /usr/sbin/qm
fi
systemctl restart pve-firewall
