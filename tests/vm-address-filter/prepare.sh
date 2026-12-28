#!/bin/bash
# inside the VM: the real Proxmox firewall, without a running Proxmox
set -eux
export DEBIAN_FRONTEND=noninteractive
hostnamectl set-hostname pve
ip=$(ip -4 -o addr show scope global | awk '{sub("/.*","",$4);print $4;exit}')
printf '127.0.0.1 localhost\n%s pve.lab pve\n' "$ip" >/etc/hosts
sed -i 's/^manage_etc_hosts.*//' /etc/cloud/cloud.cfg; touch /etc/cloud/cloud-init.disabled
curl -fsSL -o /usr/share/keyrings/proxmox.gpg https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg
echo 'deb [signed-by=/usr/share/keyrings/proxmox.gpg] http://download.proxmox.com/debian/pve trixie pve-no-subscription' >/etc/apt/sources.list.d/pve.list
apt-get update -qq
apt-get install -y -qq --no-install-recommends pve-firewall qemu-server pve-cluster ansible-core python3 tcpdump openssh-server socat
dpkg-query -W pve-firewall qemu-server pve-cluster ansible-core
ls /etc/pve
