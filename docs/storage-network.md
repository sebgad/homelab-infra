# Storage Network

NFS between the NFS server, the podman server and the Proxmox host runs over a network
that exists only inside the Proxmox host: a bridge with no physical port. Nothing on the
LAN can reach it or join it. The NFS server exports each podman share to the podman server's address
on that bridge and to nothing else, and the podman server mounts every share by the
NFS server's address there. Neither side uses DNS for this.

- Network: [playbooks/proxmox_servers/setup-network.yml](../playbooks/proxmox_servers/setup-network.yml)
- Exports: [roles/storage/zfs-nfs](../roles/storage/zfs-nfs), mounts: [roles/storage/nfs](../roles/storage/nfs)
- Firewall rule: [playbooks/nfs_servers/setup-services.yml](../playbooks/nfs_servers/setup-services.yml) (tag `ufw`)
- The Proxmox host's storage: [playbooks/proxmox_servers/nfs-storage.yml](../playbooks/proxmox_servers/nfs-storage.yml)
- Addresses: `storage_network` in `inventories/<env>/group_vars/all/env.yml`

## Why

- **`sec=sys` trusts the client's IP address.** An export to the podman server's LAN
  name is open to any LAN machine that claims that address. On the internal bridge,
  that address can only belong to the VM Proxmox put there.
- **Name-based exports depend on the NFS server's DNS.** `exportfs` resolves every
  hostname each time the exports are reloaded, and every `zfs set sharenfs` reloads
  them. An export whose name doesn't resolve at that moment simply drops out. See
  [What went wrong during the move](#what-went-wrong-during-the-move).

## Layout

```yaml
# inventories/<env>/group_vars/all/env.yml
storage_network:
  bridge: vmbr1
  cidr: <subnet>
  mtu: 1500
  addresses:
    proxmox: <host>/24        # the Proxmox host itself, for its NFS storage
    nfs_server: <a>/24
    podman_server: <b>/24
  vms:                        # Proxmox VM IDs that get a NIC on the bridge
    nfs_server: <vmid>
    podman_server: <vmid>

storage_nfs_server: "{{ storage_network.addresses.nfs_server | split('/') | first }}"
storage_nfs_client: "{{ storage_network.addresses.podman_server | split('/') | first }}"
storage_nfs_proxmox: "{{ storage_network.addresses.proxmox | split('/') | first }}"
```

`group_vars/podman_servers` passes the two plain addresses on to every dataset of the
services there, so a dataset names neither:

```yaml
service_nfs_server: "{{ storage_nfs_server }}"
service_nfs_client: "{{ storage_nfs_client }}"
```

`group_vars/identity_servers` does the same with the addresses of the second bridge.

The services on identity-server use a second bridge, see
[The second bridge](#the-second-bridge). The only NFS client on the LAN is the desktop
(paperless's consume share).

## The Proxmox host's storage

The Proxmox host mounts `kubernetes/proxmox` as its storage `nfs-server`: the VM dumps and
the image builder's disk. Whoever can write there controls the images the services pull,
and the dumps contain podman-server's secrets, so it is exported to `storage_nfs_proxmox` only.
`nfs-storage.yml` sets the export and moves the storage from another address, which `pvesm`
cannot do. Switch the image builder off first, and run `nfs_servers/setup-services.yml` with
the tag `ufw` before it.

## The second bridge

identity-server runs Authentik, Vaultwarden and the dynamic DNS updater, apart from the
other apps, so that a break-in on podman-server does not reach the logins and passwords.
Its NFS traffic has a bridge of its own, `vmbr2`, that only it and the NFS server are on.

One bridge for both would undo that. NFS trusts the client's address, and root on
podman-server could take over identity-server's address on a bridge they share, and then
mount the password database. On a bridge podman-server has no NIC on, it cannot.

It has the same shape, without an address for the Proxmox host:

```yaml
identity_storage_network:     # bridge, cidr, mtu, addresses, vms, as above

identity_nfs_server: ...      # the NFS server's address on it
identity_nfs_client: ...      # identity-server's
```

Datasets of services in the group `identity_servers` use these two instead of the
`storage_nfs_*` ones. `setup-network.yml` sets up both bridges.

## The address filter

On the LAN there is no bridge to separate the two servers: they share `vmbr0`. So the
Proxmox firewall limits podman-server's VM to its own addresses on both of its NICs, with
[vm-address-filter.yml](../playbooks/proxmox_servers/vm-address-filter.yml). Without it,
root there could take over identity-server's LAN address and get a certificate for the
logins, or the Proxmox host's on the storage network and mount its NFS storage. The
[image builder](podman-image-builder.md) runs third-party code on the same bridge, so its VM
gets the same filter.

Proxmox's own address list (`ipfilter`) is not enough. It lets packets of an open
connection pass before it checks their MAC address, and in the test a forged one still
took the address over. The filter therefore also drops what is not addressed to
the VM. [tests/vm-address-filter/run.sh](../tests/vm-address-filter/run.sh) tries
both attacks against the real `pve-firewall`, before and after.

Run the playbook again after one of the two gets a new NIC or address. It refuses to run
when a VM uses an address the inventory does not name, and undoes itself after 5
minutes if the VM cannot be reached or no longer reaches what it needs. It leaves the image
builder out while that is switched off, and says so; a filter set before stays in place.

## Building it

`setup-network.yml` has three tags, one per step:

| Tag | What it does |
| --- | --- |
| `storage-bridge` | writes the bridge to `/etc/network/interfaces.d/<bridge>` on the Proxmox host and applies it with `ifreload -a`, which leaves vmbr0 and the running VMs alone |
| `storage-nic` | hot-plugs a virtio NIC on the bridge into each VM in `storage_network.vms` (`qm set --netN`) and reads its MAC back |
| `storage-guest` | addresses that NIC inside each VM with `/etc/netplan/60-storage.yaml`, matched by MAC; turns off cloud-init's network config; checks the link by ARP |

`storage-guest` needs the MACs that `storage-nic` reads, so those tasks run under both
tags. The Proxmox host's SSH key needs a touch, so this is only ever run interactively.

Things to expect inside the VMs:

- **The NIC's name can change.** It was `ens19` at first and `eth1` after a reboot.
  Netplan matches the NIC by MAC, and nothing refers to the name.
- **cloud-init keeps running**, with `network: {config: disabled}` in
  `/etc/cloud/cloud.cfg.d/99-homelab-network.cfg`, so it leaves both NICs alone.
- **cloud-init runs again.** Adding a NIC changes the Proxmox cloud-init instance ID, so
  the next full start of the VM counts as a new instance. The SSH host keys stay, if
  `playbooks/admin_access/admin-keys.yml` has run there; otherwise run `ssh-keygen -R` for
  the name and the IP. The admin keys stored in Proxmox are written again, see
  [admin-access.md](admin-access.md#store-the-keys-in-proxmox).

## How the NFS client behaves

**The podman server keeps one NFSv4 connection to the NFS server, whatever address a
share was mounted by.** The Linux client recognises the server by its identity, not its
address (session trunking), so a share mounted by the storage address joins an existing
LAN connection rather than opening a new one.

The first NFS mount at boot decides which address that connection uses. Hence:

- Moving one service at a time doesn't work. Unmounting a share and mounting it again
  by the new address keeps it on the old connection.
- Every `fstab` entry has to name `storage_nfs_server` before the podman server boots.
  An entry left on the LAN name either pulls every mount onto the LAN, where the
  exports refuse them, or is refused itself.
- Changing addresses means changing them in `storage_network`, running each service's
  `create-zfs-datasets` and `create-nfs-mounts`, and then rebooting the podman server
  once.

`create-nfs-mounts` mounts whatever is missing and stops the run, naming the share, if
one cannot be mounted or something else is mounted in its place. A dataset that got a new
name in the inventory stays mounted from the old one, so stop the pod and unmount the
share by hand first. A changed server address is not reported; it takes effect with the
reboot.

Check it on the podman server. This should list only `storage_nfs_server`, once per mount:

```bash
findmnt -t nfs4 -n -o SOURCE | cut -d: -f1 | sort | uniq -c
```

And this should show a single server, whose `SERVER` column is the NFS server's
storage address in hex:

```bash
cat /proc/fs/nfsfs/servers
```

`findmnt` alone isn't enough, because it shows the source each share was mounted by.
The address actually in use is `addr=` in `findmnt -o OPTIONS`.

## Changing exports safely

Each `zfs set sharenfs` on the NFS server reloads **all** exports, not just the one
being set. Exports listing only `storage_nfs_client` are immune to DNS problems. A
reload can still slow everyone down while `exportfs` waits on any hostname that doesn't
resolve. Keep stale hostnames out of `sharenfs`.

To re-apply exports without touching ownership, run each service playbook with
`--tags podman-user-setup,create-zfs-datasets -e set_ownership=false -e set_permissions=false`.
Without those two flags the role runs `chown -R` and `chmod` over the whole dataset.
That is slow on the large ones, and wrong for roundcube's database share, which belongs
to container uid 70 while the inventory says 999.

## What went wrong during the move

The move on 2026-10-26 caused an outage of about 40 minutes. It is written down here
because the same failure can come back for anything that still exports by name.

1. The NFS server's `systemd-resolved` had fallen back from the internal DNS server to
   its public fallback, which doesn't know internal names.
2. Preparing the services re-ran `zfs set sharenfs` for every dataset. Each reload
   re-resolved the podman server's LAN name, which failed, so that entry dropped out of
   every export. The kernel's client table (`/proc/net/rpc/auth.unix.ip/content`)
   showed the podman server with `-no-domain-`.
3. The podman server's NFSv4 lease renewals failed with error 13 (access denied). The
   server revoked the client's state, and processes holding files got stuck in `D` state.
4. `systemctl restart systemd-resolved` and `exportfs -ra` on the NFS server restored
   access. The stuck processes only cleared with a reboot of the podman server, which
   was the planned last step of the move anyway.

At the next boot three pods failed with `conmon exited prematurely` and
`rootless netns: kill network process: permission denied`. That was podman under heavy
boot load, not NFS; a restart of their user units fixed it.

## Still open

- **Backup copies.** zfs-autobackup copies the `sharenfs` property to the copies under
  `backup/zfs-autobackup`, so they get exported too. Those naming the podman server are
  now `off`. The others still carry it, but are not mounted and so not exported. The backup
  job should drop the property on receive.
- **DNS fallback.** The NFS server still has a public DNS fallback configured.
- **Old datasets.** `kubernetes-fast/roundcube/roundcube-temp` and
  `kubernetes-fast/stirling` are no longer shared or mounted, but still exist.
