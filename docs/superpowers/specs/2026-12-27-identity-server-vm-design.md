# A separate VM for logins and passwords: design

Approved 2026-12-27.

## Why

Authentik and Vaultwarden hold the most valuable secrets in this homelab. Today they
share one VM, and one kernel, with every other app. Rootless users and the egress filter
contain a compromised container. They do not contain an attacker who gets root on
podman-server, who today can:

- read the data of every service, because the NFS exports trust that server's address;
- read logins and change the Vaultwarden web page, because its nginx decrypts all HTTPS;
- change public DNS and issue certificates, because the Netcup API key is stored there twice:
  for acme.sh and in the `netcup` dynamic DNS pod.

## Goals

- Root on podman-server gives no access to Authentik's or Vaultwarden's data, HTTPS
  traffic or certificates, nor to public DNS.
- The other apps keep working as they do now, for LAN and internet clients.
- Until the cleanup phase, every step can be undone without restoring data.

## Not goals

- **Availability.** The VM runs on the same Proxmox host and uses the same nfs-server. It adds a
  dependency: access from the internet to every app goes through it.
- Protection against a compromised Proxmox host, nfs-server, control node or container image.
- Moving monitoring or any other app. The VM stays small.

## Approaches

| Approach | Trade-off |
| --- | --- |
| **A. One VM for Authentik and Vaultwarden, which also takes incoming HTTPS (chosen)** | Closes all three gaps. Internet access to everything depends on this VM. |
| B. The same VM, but podman-server keeps incoming HTTPS and passes these two names through | Fewer changes, but podman-server stays in the path of every login and holds a wildcard certificate that is valid for both names. |
| C. One VM each for Authentik, Vaultwarden and the proxy | Separates the two apps from each other as well, for three times the upkeep and more RAM. |
| D. Stay on podman-server and harden it | No new VM, but it is still one kernel and one NFS client. |

## Overview

```
Internet :443 ──> identity-server (nginx, sorts by hostname without decrypting)
                    ├─ authentik.<domain>, vaultwarden.<domain>
                    │     decrypted here ──> pods on loopback
                    ├─ the other public names, by list
                    │     still encrypted ──> podman-server :8443 ──> its nginx ──> pods
                    └─ any other name: connection closed

LAN ──> each name resolves to the VM that serves it

identity-server ── vmbr2 ──┐
                           ├─ nfs-server
podman-server ──── vmbr1 ──┘
```

## The VM

- **Name:** `identity-server`, inventory group `identity_servers`. The unused
  `authentik-server` entries (inventory, DNS, egress filter) are removed.
- **Size:** 2 vCPUs, 3 GB RAM, 32 GB disk. The two pods use about 1.1 GB today.
- **Host capacity, checked 2026-12-27:** 6.4 GiB of RAM is available, which is enough. `local-lvm`
  is 88% full with 16 GiB free, which is not. Free space there before creating the VM. The pool
  is thin-provisioned, so the VM could be created anyway, but if the pool ever fills up, writes
  fail for every VM on it.
- **Disk on `local-lvm`, no vzdump job, no cloud-init snippet from the NFS storage.** That
  storage, `kubernetes/proxmox`, is exported to the Proxmox host's LAN address, which root on
  podman-server could take over. A disk image or dump there would undo the separation.
- **Recovery is a rebuild, not a restore.** The app data is on ZFS, user IDs are in
  the inventory, and certificates can be reissued. `disaster-recovery.md` gets the steps.
- **Start order:** dns-server, nfs-server, identity-server, podman-server.
- **Runs:** nginx, the `authentik`, `vaultwarden` and `netcup` pods, acme.sh, Telegraf and
  the egress filter. No Cockpit.
- **Open ports:** 443 from anywhere, 80 from the LAN (redirect only), 636 from the LDAP
  clients, 22 from `ADMIN_HOSTS`.

## Storage

- **A second internal bridge, `vmbr2`**, connects only nfs-server and identity-server; the
  Proxmox host has no address on it. On the shared `vmbr1`, root on podman-server could take
  over the new VM's address, and an address is all that NFS checks here.
- The datasets of the three services are exported to identity-server's `vmbr2` address only.
- `STORAGE_NETWORK` and `setup-network.yml` handle one bridge today and have to handle two.
- User IDs and subordinate ranges must be identical on the new VM, because they own the data.
  All three are already pinned in the inventory.
- Backup copies inherit export settings. The check after each move therefore covers all
  exports, not only the live datasets.

## HTTPS

**On identity-server:** nginx's `stream` module (package `libnginx-mod-stream`) reads the
hostname from the TLS handshake and forwards the connection. The local vhosts listen on
loopback.

**On podman-server:** the public vhosts get a second listener on 8443, open only to
identity-server. The existing 443 listener stays for the LAN and is closed to everyone else.
Nextcloud has its own vhost template and needs the same change.

**Client addresses:** both hops use the PROXY protocol, and podman-server accepts it only
from identity-server.

> **The risk to test for:** if the real address got lost, internet visitors would appear to
> come from identity-server, a LAN address, and pass every LAN-only rule. Two safeguards:
> identity-server forwards only listed public names, never an internal one, and
> internal vhosts get no 8443 listener.

## Certificates and DNS

identity-server issues all certificates that podman-server issues today:

| Certificate | Private key on |
| --- | --- |
| `authentik.<domain>`, `vaultwarden.<domain>` | identity-server only |
| The apex and podman-server's other public names, listed one by one | podman-server (copy) |
| `*.int.<domain>`, `podman-server.int.<domain>`, `mail.int.<domain>` | podman-server (copy) |

- **There is no public wildcard any more.** The catch-all vhost for unknown public names, which
  uses it, goes away too.
- **Copying:** after a renewal, identity-server pushes the files over SSH with a key that can
  only write to a drop directory. podman-server's firewall allows SSH from it for this.
  podman-server checks that key and certificate match,
  installs them and runs the existing hooks (nginx, Cockpit, dovecot).
- **Expiry alert:** Telegraf checks the certificate each name serves, and Grafana sends
  mail 14 days before one expires. A failed push would otherwise go unnoticed, as the expired
  LDAPS certificate did.
- **LDAPS** moves to `authentik.<domain>:636`. An internal name would be covered by the
  `*.int` wildcard, which podman-server keeps.
- **The Netcup key** is then on identity-server and nfs-server, which uses it for its own
  certificate. The dynamic DNS pod moves because it holds the key as well.
- **LAN DNS:** both names point to identity-server. All other names stay as they are.

## Apps that log in through Authentik

Nextcloud, Immich, Paperless, Home Assistant, both Grafanas, Dovecot, Roundcube and
Porchboard reach Authentik through a `hostAliases` entry that points to their own host.
That entry goes away, and the egress filter lets podman-server's service users reach
identity-server on 443. On identity-server, Vaultwarden and the LDAP container keep theirs.

The egress filter also runs on identity-server. Its one LAN exception is podman-server
on 443, for the metrics agents that write to InfluxDB.

## Changes to the Ansible code

- The `authentik`, `vaultwarden` and `netcup` groups contain `identity_servers` instead of
  `podman_servers`, and their playbooks target that group.
- System setup, firewall, certificates, egress filter and Telegraf run on both VMs, with
  their differences in group vars.
- `nginx-reverse-proxy` gets configurable listeners. `acme-certificate` gets additional names.
- `podman_monitor_users` becomes a list per host. Alerts and dashboards use the combined list.
- identity-server does not publish pod status over MQTT, because that needs the shared MQTT
  password. `kube-unit` has to make its podman-monitor timer optional. Home Assistant loses
  the status of these three pods; Grafana keeps it.

## Moving over

Each phase ends in a working state.

| # | Phase | Undo |
| --- | --- | --- |
| 0 | Free space on `local-lvm`: at least 40 GiB available before the VM is created. The hostname sorting and PROXY protocol were tried out in containers on 2026-12-27 and work. | – |
| 1 | Build the VM, `vmbr2`, firewall and egress filter. Nothing uses it yet. | Delete the VM |
| 2 | Issue the new certificates and push podman-server's. Its other vhosts switch to them; Authentik and Vaultwarden stay on the old wildcard for now. | Switch the paths back |
| 3 | Add the 8443 listeners. identity-server forwards **all** public names to podman-server. Then change the router's port 443 forward. | Change the forward back |
| 4 | Point LAN DNS for both names to identity-server. Add the egress exception, then redeploy the apps without `hostAliases`, one by one. | Revert per app |
| 5 | Move Vaultwarden, then Authentik with LDAPS, then `netcup`. | See below |
| 6 | Clean up, after two weeks without problems. | None |

After phase 4 all traffic already takes its final route, so phase 5 only changes where a pod
runs. Each app is down only for its own move.

**Moving one app (phase 5)**

1. Take a database dump. Stop the pod on podman-server and remove its `.kube` unit, so that
   it cannot start again at boot.
2. Take a ZFS snapshot.
3. Unmount its shares on podman-server and remove them from `fstab`. The NFS role never does
   this.
4. Export the datasets to identity-server, with `set_ownership=false` and
   `set_permissions=false`. Otherwise the role changes the mode of Postgres's data directory.
5. Mount the shares and **check that the database files are there** before starting the pod.
   Postgres creates a new database in an empty directory.
6. Start the pod and switch the name to the local vhost.

To undo a move, run it in reverse. The data stays in the same dataset, so nothing written in
between is lost.

With Authentik, the desktop's LDAP address (`sssd`, not in this repo) changes too. Do not
clear the sssd cache: it keeps desktop logins working until LDAPS answers again.

**Cleanup (phase 6)**

- Revoke the old public wildcard certificate and remove acme.sh from podman-server.
- Replace the Netcup key and update every vault that contains it. Old copies survive in
  podman-server's dumps and snapshots.
- Remove the old podman secrets, vhosts and firewall rules (636, and 443 from anywhere).
- Remove the three users from podman-server. **Check that nothing is mounted under their home
  directories first**, or deleting them deletes the data.

## Checks before calling it done

- As root on podman-server, mounting an Authentik or Vaultwarden share fails, also with
  identity-server's address set on its `vmbr1` interface.
- `exportfs -s` on nfs-server lists none of the three services for podman-server, backup
  copies included.
- From a mobile connection: every public app loads, internal names and Vaultwarden's
  `/admin` do not, and the logs show the real client address.
- Login works in every app listed above, in Vaultwarden, and on the desktop after "Backend
  is online" appears in the sssd journal.
- A forced renewal reaches podman-server, and nginx, Cockpit and dovecot serve the new
  certificate.
- The dynamic DNS pod updates the public address from its new home.
- After a full Proxmox reboot, everything comes up without help.

## Known limits

- **podman-server can probably still take over the Proxmox host's LAN address** and reach
  `kubernetes/proxmox`, with VM dumps and snippets in it. This exists today. The design keeps
  identity-server out of that storage but does not close the hole; Proxmox's per-VM address
  filter could, as a separate change.
- podman-server keeps the `*.int` wildcard, so root there can still impersonate internal names.
- Authentik and Vaultwarden share a kernel with each other.
- Public app names become visible in certificate transparency logs, where only the
  wildcard appeared before.

## Left to the implementer

VM ID, addresses, the subnet of `vmbr2`, how podman-server checks and installs pushed
certificates, and how the shared playbooks are split up.
