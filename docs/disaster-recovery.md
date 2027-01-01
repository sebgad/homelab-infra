# Disaster Recovery

How to rebuild this homelab from nothing, and what has to exist outside it for that to
be possible at all.

- Backup jobs: [playbooks/nfs_servers/setup-storage.yml](../playbooks/nfs_servers/setup-storage.yml)
- Backup monitoring: [zfs-backup-job-monitoring.md](zfs-backup-job-monitoring.md),
  [zfs-snapshot-monitoring.md](zfs-snapshot-monitoring.md)
- VM provisioning: [scripts/create-cloudimage-proxmox-template.sh](../scripts/create-cloudimage-proxmox-template.sh),
  [scripts/create-cloudimage-proxmox-vm.sh](../scripts/create-cloudimage-proxmox-vm.sh)
- WireGuard tunnel to the offsite host: [playbooks/nfs_servers/setup-network.yml](../playbooks/nfs_servers/setup-network.yml)

The backup side of this is in good shape: snapshots are taken, thinned, mirrored offsite
over WireGuard and monitored end to end. The restore side has never been exercised, and
depends on secrets that live nowhere in this repository. That asymmetry is what
this document exists to close.

## The four tiers

A restore is not one problem. These fail independently and are protected differently:

| Tier | What | Where it lives | Replaceable? |
| --- | --- | --- | --- |
| **Code** | `playbooks/`, `roles/`, `docs/`, the VS Code extension | public GitHub | yes — could be rewritten |
| **Configuration** | `inventories/` — `hosts.ini`, `env.yml`, 23 encrypted `vault.yml` | git-ignored; backup chain + emergency kit | **no** |
| **Data** | ZFS datasets under `kubernetes` / `kubernetes-fast` | live → `backup/zfs-autobackup` → offsite mirror | no |
| **Keys** | vault passphrase, ZFS encryption key, `wg0.conf` | **outside every backup** | **no** |

Tiers 1 and 3 are handled. Tiers 2 and 4 are where a real restore fails.

## The secrets that are not in this repository

Everything else can be derived from these. Without them the backups are inert bytes.

### 1. The Ansible vault passphrase

Opens all 23 `vault.yml` files. Those hold every service credential, the SSH key Ansible
logs in with ([admin-access.md](admin-access.md)) *and* the WireGuard keys
(`wg_private_key`, `wg_preshared_key`, `wg_peer_public_key`, `wg_endpoint`) that
[setup-network.yml](../playbooks/nfs_servers/setup-network.yml) renders into
`/etc/wireguard/wg0.conf`. Lose the passphrase and you lose the tunnel to the offsite
host along with everything else.

It is on the recovery sheet. `inventories/vault-password.age` holds it too, but only the
YubiKey opens that file: with a lost YubiKey, the paper is the only way in.

### 2. The ZFS encryption key

`backup/zfs-autobackup` is encrypted: the local job receives with `--encrypt` and calls
`load_backup_key` before it runs. The offsite job deliberately **does not** load it —
zfs-autobackup sends an encrypted source as a raw stream, so the offsite host never sees
the key.

That is the right design, and it has a consequence worth stating plainly:

> **The offsite backup cannot be read without the ZFS encryption key.** Not by an
> attacker who steals the offsite host, and not by you.

The key is `zfs_autobackup_key` in the nfs-server vault.
[setup-storage.yml](../playbooks/nfs_servers/setup-storage.yml) writes it to
`/root/zfs-autobackup.key`, where the dataset's `keylocation` points (`keyformat hex`).
Nothing in this repository creates the encrypted dataset itself. The key is on the
[recovery sheet](#the-emergency-kit) too, because the vault may be lost with the inventory.

### The circular dependency

**Vaultwarden runs inside the homelab it would be used to restore.** If the vault
passphrase or the ZFS key live only in Vaultwarden, neither is reachable during the exact
event they are needed for.

The same applies to anything else stored only inside the homelab — Nextcloud notes,
Paperless documents, the password manager's own export.

### The emergency kit

One sealed envelope, physically outside the homelab. Whoever holds it can open everything.

- [ ] **The recovery sheet**, on paper: the Ansible vault passphrase, the ZFS key, the logins
      of the offsite and the Proxmox host, and `wg0.conf`. Without `wg0.conf` the offsite
      host cannot be reached at all; see the deadlock below
- [ ] **A USB stick** with an encrypted bundle of `inventories/`, a copy of `~/.ssh` and this
      document. The servers do not need that copy, their key is in the vault; it is for
      GitHub and other machines
- [ ] This document, on paper
- [ ] The recovery keys for `root@pam` on Proxmox, and the
      [recovery codes](#authentik-recovery-codes) and password of Authentik's `admin`
- [ ] The logins of the accounts outside the homelab, with their second factors: Netcup
      (domain and DNS), the email account that receives its password resets, GitHub, Docker
      Hub and the router. Vaultwarden is down when they are needed, and they are not on the
      recovery sheet

The sheet and the inventory bundle are what make a restore possible with no surviving
infrastructure. The kit is not a convenience copy — it is the authoritative one.

Print the sheet with the script below. It takes the vault passphrase from the YubiKey, or asks
for it with `--ask`. It keeps the sheet in RAM and removes it after printing. The logins on it
come from the vault of the group `recovery`.

```fish
./scripts/print-recovery-sheet.sh
./scripts/print-doc.sh docs/disaster-recovery.md
```

Write the stick as described in [Refreshing copy 4](#refreshing-copy-4). Print the sheet again
whenever something on it changes. An emergency kit that was correct two years ago is a
document, not a backup.

### Authentik recovery codes

A code replaces the YubiKey, not the password, and works once. Every account needs its own.
`admin` matters most, because it is the only active administrator.

1. Log in as the account and open Settings → MFA Devices.
2. Enroll → Static tokens. Print the codes with the account's name, then continue, which
   saves them.
3. Test one in a private browser window, and cross the used code out.

The normal login page leads to the passwordless flow, which accepts YubiKeys only. To log in
with a code, open this address, enter the password, cancel the YubiKey prompt and choose the
codes from the list of methods:

```
https://<authentik address>/if/flow/default-authentication-flow/
```

Write the address on the paper with the codes.

When only a few are left, enroll a new set and delete the old one. The codes are in
Authentik's database, so a restore from a backup older than the codes does not know them.
Then, or when the codes are lost, see [Locked out of Authentik](#locked-out-of-authentik).

## Where the configuration lives

`inventories/` is git-ignored so this repository can be public. That protects the domain,
the DNS zone and the vaults from disclosure — and it removes the single most
irreplaceable directory from the thing that was implicitly backing it up.

It is kept **on the backup chain, not with a hosting provider**. No third party holds the
vault ciphertext, so no OAuth app, access token or account compromise can reach it, and
Ansible Vault's fixed PBKDF2 work factor of 10,000 iterations never has to hold the line
alone.

### The deadlock this creates

Storing the inventory *only* on the backup does not work, and the reason is worth
spelling out because it is invisible until the day it matters:

```
inventory   ->  contains vault.yml
vault.yml   ->  contains wg_private_key / wg_preshared_key / wg_endpoint
those keys  ->  render /etc/wireguard/wg0.conf
wg0.conf    ->  the only route to the offsite host
offsite     ->  where the backup lives
backup      ->  where the inventory is
```

[setup-storage.yml](../playbooks/nfs_servers/setup-storage.yml) brings `wg-quick@wg0` up,
adds a route to the offsite host and tears both down again — that host is unreachable
outside the backup window. So reading the backup needs the vault, and the vault is in the
backup.

The local hop does not rescue it either: `backup/zfs-autobackup` lives *on the NFS
server*. If that is the machine being restored, the local copy went with it.

**`wg0.conf` in the emergency kit is what breaks the cycle**, and it is required whether
or not the inventory is stored here — without it the offsite host is already unreachable
after a workstation loss.

### The four copies

| # | Copy | Purpose |
| --- | --- | --- |
| 1 | Workstation `inventories/` | live working copy |
| 2 | Bare repo on a backed-up dataset | version history, day to day |
| 3 | `backup/zfs-autobackup` | local snapshot chain, encrypted |
| 4 | **Emergency kit bundle** | the only copy a restore may depend on |

Four copies, two media, one offsite, zero third parties.

### Setting up copy 2

[setup-inventory-repo.yml](../playbooks/nfs_servers/setup-inventory-repo.yml) creates the
dataset, sets `zfs_autobackup:backup-kubernetes=true` on it and initialises a bare
repository. That property is the load-bearing part: zfs-autobackup selects its sources by
it, so a dataset without it is skipped **silently** — no error, no snapshot, and nothing
to notice until a restore needs it. The playbook reads the property back and fails if it
did not take.

```bash
git -C inventories remote add backup ssh://nfs-server/kubernetes/inventory/inventory.git
git -C inventories push -u backup main
```

`nfs-server` is the name from `~/.ssh/config` ([admin-access.md](admin-access.md#everyday-use)),
so each push needs the YubiKey.

Push whenever a vault changes. It is small, it is text, and its history is the only record
of what a credential used to be.

### Refreshing copy 4

The bundle holds only what is committed, so commit first. Use the vault passphrase for `age`,
because it is on the recovery sheet.

```fish
udisksctl mount -b /dev/disk/by-label/RECOVERY
set usb (findmnt -no TARGET -S LABEL=RECOVERY)
git -C inventories bundle create /dev/shm/inv.bundle --all
age -p -o $usb/inv.bundle.age /dev/shm/inv.bundle
tar -C ~ -c .ssh | age -p -o $usb/ssh-keys.tar.age
cp docs/disaster-recovery.md $usb/
rm /dev/shm/inv.bundle
ls -l $usb   # three files, all from today
```

Do this on the same occasions as a vault change, then check it as in
[Testing it](#testing-it). A kit holding last year's vault opens nothing.

## Full restore runbook

Order matters. Every phase depends on the one before it.

### Phase 0 — establish what survived

Before rebuilding anything, determine which tiers are actually gone. A lost podman server
is a different job from a lost NFS server, which is a different job again from a lost
site. Restoring more than necessary is how a recoverable incident becomes an unrecoverable
one.

If the HDD bay survived, the VMs do not have to be rebuilt: three of the four have weekly
dumps on it, see [VM dumps](#vm-dumps).

### Phase 1 — recover the secrets

Open the emergency kit. Without tier 4 nothing below is possible; stop here and solve that
first rather than proceeding hopefully.

### Phase 2 — rebuild a control node

Any machine with `uv`, `git` and `age`. The inventory comes from the kit, not from
the backup — at this point nothing that could serve it is running yet:

```bash
git clone https://github.com/<user>/homelab-infra.git
cd homelab-infra
age -d -o /dev/shm/inv.bundle /media/usb/inv.bundle.age
git clone /dev/shm/inv.bundle inventories && rm /dev/shm/inv.bundle
age -d /media/usb/ssh-keys.tar.age | tar -x -C ~   # optional, for GitHub and other machines

uv sync
uv run ansible-vault view inventories/production/group_vars/nfs_servers/vault.yml > /dev/null && echo OK   # proves the passphrase
```

Ansible needs no key file, it logs in with the key from the vault. Run the playbooks with
`--ask-vault-password`, or with the YubiKey as in [admin-access.md](admin-access.md#everyday-use).
For logins by hand, run `ssh-keygen -K` in `~/.ssh` to get the file for the YubiKey key. The
servers accept SSH only from `admin_hosts`, so give this machine the address of the old one.

If the kit is missing or stale, the fallback is the long way round: bring up WireGuard by
hand from the `wg0.conf` in the kit, pull the raw stream off the offsite host (phase 5),
load the ZFS key, and read the inventory out of the restored dataset. That path needs the
ZFS key and `wg0.conf` regardless — which is why both are on the recovery sheet and not only
in the vaults.

### Phase 3 — rebuild the hosts

Proxmox first, then the cloud-image template, then the VMs:

```bash
./scripts/create-cloudimage-proxmox-template.sh
./scripts/create-cloudimage-proxmox-vm.sh
```

The scripts set no SSH key. Before the first start of each VM, give it the admin keys
([A new machine](admin-access.md#a-new-machine)), or Ansible cannot log in:

```bash
qm set <vmid> --ciuser <ansible_user from hosts.ini> --sshkeys <file with the admin keys>
```

Give each VM the hostname and address its `hosts.ini` entry expects — the playbooks and
the DNS zone both assume them. Bring up the **DNS server first**: almost everything else
in `group_vars` is expressed as a name under `dns_zone.internal.name`.

### Phase 4 — configure, but do not start services

Run the infrastructure playbooks from the Playbook Runner dashboard, in dependency order:

1. `proxmox_servers` → `setup-network.yml`, which creates both storage bridges
2. `dns_servers` → `dns-server-sites.yml`
3. `nfs_servers` → `setup-system.yml`, `setup-network.yml`, `setup-users.yml`, `setup-storage.yml`,
   `setup-services.yml` (opens NFS to the storage networks; without it every mount hangs)
4. `identity_servers` → `identity-server-sites.yml`
5. `podman_servers` → `setup-system.yml`, `certificate-drop.yml`
6. `identity_servers` → `certificates.yml`, which sends podman-server its certificates
7. `podman_servers` → `reverse-proxy.yml`
8. Optional: `diagnostics` → `diag-account.yml`, with a new key
   ([diagnostics-account.md](diagnostics-account.md))

identity-server is rebuilt, never restored: it holds nothing that is not in this
repository, the vaults or on the NFS server. See
[below](#identity-server-lost-rebuild-it) for creating the VM.

The ZFS pools must exist and be **encrypted with the original key** before
`setup-storage.yml` is useful. Creating a fresh key here makes the offsite data
permanently unreadable — this is the irreversible step in the whole procedure.

Certificates need no restore — `certificates.yml` re-issues them into
`shared_cert_directory`. They need the netcup DNS API credentials from the vault to answer
the DNS-01 challenge, which is one more thing that fails silently if phase 1 was skipped.

### Phase 5 — restore the data, before anything starts

This is the step whose ordering people get wrong. A service started against an empty
dataset initialises a fresh database, and then the restore is writing over live state.

Pull the raw stream back from offsite into the local backup pool, then from there into the
live pools:

```bash
# offsite -> local backup pool (raw; no key needed on either side)
ssh root@<offsite-host> "zfs send -w -R <offsite-pool>/zfs-autobackup/kubernetes@<snapshot>" \
  | zfs recv -F backup/zfs-autobackup/kubernetes

# local backup -> live (key must be loaded)
zfs load-key backup/zfs-autobackup
zfs send -R backup/zfs-autobackup/kubernetes@<snapshot> | zfs recv -F kubernetes
```

Repeat for `kubernetes-fast`. Verify the NFS exports and mount points match what
`group_vars/<service>/env.yml` declares before continuing.

> These commands are a sketch of the right shape, not a verified procedure. Confirm them
> in a drill (see below) rather than during an outage.

### Phase 6 — start the services

The three services on identity-server come first, because most of the others log in
through Authentik: `authentik.yml`, `vaultwarden.yml`, `netcup.yml`. Authentik and
Vaultwarden refuse to start without a database on their mounted share.

Run each service playbook, or use the `podman-kube-start` tag. Start one service and
verify it fully before starting the rest — a systematic problem (wrong mount point, wrong
UID, unloaded key) is far cheaper to find once than twenty times.

`reverse-proxy.yml` only opens the base ports (SSH, Cockpit, 80, 443, LDAPS).
Services that publish ports of their own open them in their own playbooks, under
the `ufw` tag: dovecot (IMAP), homeassistant (MQTT), nextcloud (Talk TURN) and
rustdesk. A run scoped to `deploy-app` and `podman-kube-start` skips them, and the
service comes up but nobody can reach it — UFW drops the traffic silently. Run
each of those playbooks with `--tags ufw` as well.

Then run `podman_servers` → `egress-filter.yml`, which limits what the service users
can connect to. It tests itself as the immich user on podman-server, as the vaultwarden
user on identity-server and against nginx, so all of them have to exist first.

### Phase 7 — verify

- `monitoring` → `monitoring.yml`, then check the ZFS snapshot and backup-job dashboards
- Confirm the backup timers are enabled and the **first new backup completes** — a restore
  that leaves backups broken has traded one disaster for a later one
- Walk the service list in [homepage's services template](../playbooks/homepage/templates/config/services.yaml.j2)

## Partial failures

Far more likely than total loss, and worth rehearsing separately:

**One dataset corrupted** — roll back to a snapshot on the live pool; no offsite involved.
`zfs rollback` is the whole procedure.

**One service broken** — stop the pod, restore that dataset from `backup/zfs-autobackup`,
start it. Do not run a full playbook to fix one service.

**Offsite host lost** — data is safe; you are down to two copies. Rebuild the offsite pool
and let the mirror re-establish. Watch for the "incompatible snapshot" failure mode the
offsite script's comments describe.

**One VM broken, its data intact** — put its last dump back, see [VM dumps](#vm-dumps).

**NFS server lost, offsite intact** — the real test of this document. Phases 3 through 5.

**identity-server lost** — nothing is reachable from the internet, and nobody can log in
through Authentik. The data is safe on the NFS server. Rebuild the VM, see below.

**Nobody can log in to Authentik, but it runs** — create a login link on identity-server, see
[Locked out of Authentik](#locked-out-of-authentik).

**Proxmox host lost, HDD bay intact** — restore the VMs from their dumps, see below.

### Locked out of Authentik

With SSH access to identity-server, a login link needs neither password nor YubiKey. This one
is for `admin` and valid for 10 minutes:

```bash
cd /
sudo -u authentik env XDG_RUNTIME_DIR=/run/user/$(id -u authentik) \
  podman exec authentik-server ak create_recovery_key 10 admin
```

It prints a path. Put Authentik's address in front of it and open it in the browser, then
enroll a new YubiKey and new codes. Whoever has the link is logged in as `admin`. The command
is taken from Authentik 2026.11 and has not been tried here.

### VM dumps

Every Sunday from 22:00, [vzdump-backup.yml](../playbooks/proxmox_servers/vzdump-backup.yml)'s
jobs dump three VMs. There are no Proxmox snapshots (`qm listsnapshot` is empty); the
snapshots elsewhere in this document are ZFS snapshots of the data.

| VM | Dumps on the storage `nfs-server` | Dump on the Proxmox host (`local`) |
| --- | --- | --- |
| dns-server, podman-server | the last 3 | none |
| nfs-server | the last 3 | the last one |
| identity-server | none, on purpose, see [below](#identity-server-lost-rebuild-it) | none |

`nfs-server` is `kubernetes/proxmox/dump` on the HDD bay, so it is part of the ZFS backups
too. A dump holds the VM's own disk. The services' data is on the NFS server and stays as it
is.

Dumps from before 2027-01-01 do not know the admin keys of today: such a VM opens only with the
old key files, as long as they exist, or through `qm guest exec`. After any restore, run
`playbooks/admin_access/admin-keys.yml` with `--limit <machine>`, because a dump also brings
retired keys back, and [store the keys in
Proxmox](admin-access.md#store-the-keys-in-proxmox) again.

To put one VM back while the Proxmox host still runs:

```fish
pvesm list nfs-server --content backup
qm shutdown <vmid>
qmrestore nfs-server:backup/vzdump-qemu-<vmid>-<date>.vma.zst <vmid> --storage local-lvm --force 1
```

`--force 1` replaces the VM's disk, so everything on it since the dump is gone. To look into a
dump first, restore it to an unused ID with `--unique 1` and leave that VM off. Before starting
the restored VM:

- **podman-server** — do not start a dump from before a service moved to another server: it
  would start that service again, with an empty database. For authentik, vaultwarden and
  netcup that means any dump older than 2026-12-28. After the start, run the playbooks that
  changed since the dump, and `vm-address-filter.yml`.
- **nfs-server** — shut podman-server and identity-server down first, and restore from
  `local:backup/…`, because the other storage is served by this VM. The `kubernetes-fast`
  disk is not in the dump: Proxmox keeps it as `unused0`. Attach it again before the start
  with `qm set <vmid> --scsi1 <volume of unused0>,backup=0,ssd=1,discard=on`.

### identity-server lost: rebuild it

It is not in the weekly dumps on purpose: a dump would put the certificate keys and the
DNS credentials on the NFS server, outside the separation this VM exists for.

1. On the Proxmox host, create the VM from the cloud-image template, with the ID from
   `proxmox_vmids` and the address from `identity_server_lan_address`:

   ```fish
   qm clone <template> <vmid> --name identity-server --full --storage local-lvm
   qm set <vmid> --cores 2 --memory 3072 --onboot 1 --ciuser identity-server --sshkeys <file with both admin keys>
   qm set <vmid> --ipconfig0 ip=<address>/24,gw=<router> --nameserver <dns-server>
   qm set <vmid> --scsi0 "$(qm config <vmid> | sed -n 's/^scsi0: //p'),discard=on"
   qm disk resize <vmid> scsi0 16G
   qm start <vmid>
   ```

   The file with both keys has to be on the Proxmox host: [A new
   machine](admin-access.md#a-new-machine).

2. Remove its old host key on the control node (`ssh-keygen -R`), then run
   `proxmox_servers/setup-network.yml` for its NIC on the storage bridge,
   `proxmox_servers/nfs-server-hook.yml` for the start order, and
   `identity_servers/identity-server-sites.yml`.
3. Run `podman_servers/certificate-drop.yml`, because the key for sending certificates is
   a new one, then `identity_servers/certificates.yml`. Each of the five certificates takes
   about 15 minutes. podman-server keeps its current ones until the new ones arrive.
4. Create the service users: run `authentik.yml`, `vaultwarden.yml` and `netcup.yml` once
   with `--tags podman-user-setup`. The next step needs them.
5. Run `podman_servers/egress-filter.yml`, `monitoring/setup-telegraf.yml` and
   `monitoring/setup-host-metrics.yml`, each with `--limit identity_server`.
6. Run the three service playbooks in full, each with
   `-e set_ownership=false -e set_permissions=false`.

### Proxmox host lost: restore the VMs with qmrestore

[vzdump-backup.yml](../playbooks/proxmox_servers/vzdump-backup.yml) dumps dns-server,
nfs-server and podman-server every week into `kubernetes/proxmox/dump`, on the HDD bay. So
these VMs come back from their dumps (identity-server is rebuilt, step 10), and the `kubernetes` and `backup` pools are not
restored at all. Only `kubernetes-fast` is, because it is a virtual disk on the host.

Restoring a real dump to a spare VM ID has been tested. The path as a whole has not. If
the bay is gone too, use the full runbook above.

1. Install Proxmox on the old address, with `vmbr0` and `local-lvm`, and add
   Ansible's public key, the first of `admin_ssh_keys`, for root. Then run
   `playbooks/admin_access/admin-keys.yml` with `--limit pve` for the others.

2. Attach the bay and copy the newest dump of each VM and the cloud-init snippets to local
   storage. Read-only, and released again, because nfs-server has to import this pool:

   ```fish
   zpool import -f -o readonly=on -R /mnt/rescue kubernetes
   cp /mnt/rescue/kubernetes/proxmox/dump/vzdump-qemu-<vmid>-<newest>.vma.zst /var/lib/vz/dump/
   cp -a /mnt/rescue/kubernetes/proxmox/snippets/. /var/lib/vz/snippets/
   zpool export kubernetes
   ```

3. Restore each VM under its old ID, from `proxmox_vmids`. Do not start anything yet:

   ```fish
   qmrestore /var/lib/vz/dump/vzdump-qemu-<vmid>-<newest>.vma.zst <vmid> --storage local-lvm
   ```

4. Run `playbooks/proxmox_servers/setup-network.yml` to recreate `vmbr1` and `vmbr2`. The
   restored NICs need them, and a VM does not start on a missing bridge.

5. Prepare nfs-server. Its `kubernetes-fast` disk was excluded from the dump, so add an
   empty one. Remove the hookscript, which is not on the new host yet, and check the USB
   passthrough, because `host=<bus>-<port>` depends on where the bay is plugged in:

   ```fish
   qm set <vmid> --scsi1 local-lvm:64,backup=0,ssd=1,discard=on
   qm set <vmid> --delete hookscript
   lsusb -t
   qm set <vmid> --usb0 host=<bus>-<port>,usb3=1
   ```

6. Start dns-server, then nfs-server. **Not podman-server**: a pod started against a missing
   database initialises a fresh one.

7. On nfs-server, as root, check that `kubernetes` and `backup` imported, then restore
   `kubernetes-fast` from the local backup. Finish before the next 01:00 backup run:

   ```fish
   zpool create kubernetes-fast /dev/disk/by-id/<new disk>
   zfs load-key backup/zfs-autobackup
   zfs send -R backup/zfs-autobackup/kubernetes-fast@<snapshot> | zfs recv -F kubernetes-fast
   ```

8. Check `mountpoint` and `sharenfs` on the restored datasets, run `zfs mount -a`, and only
   then start podman-server. Run `playbooks/admin_access/admin-keys.yml` on the three restored
   VMs, and [store the keys in Proxmox](admin-access.md#store-the-keys-in-proxmox): the dumps
   bring retired keys back.

9. Add the NFS storage back, with no trailing slash on the path, and reapply the host setup.
   nfs-server exports it to the host's address on `vmbr1` only:

   ```fish
   pvesm add nfs nfs-server --server <storage_nfs_server> --export /kubernetes/proxmox \
     --content backup,images,iso,snippets,vztmpl,rootdir,import --options rw,noatime,vers=4.2
   ```

   Then run `playbooks/proxmox_servers/nfs-server-hook.yml` and `vzdump-backup.yml`, which
   put the hookscript, start order, nightly snippet sync and backup jobs back, and
   `firewall.yml`, which limits the web UI and SSH to `admin_hosts` and masks rpcbind.
   Once podman-server and identity-server (step 10) run again, `vm-address-filter.yml`
   limits podman-server to its own addresses. It covers the image builder too, but only in
   a run while that VM is up. `reboot-vms.yml` puts back the timer that reboots the VMs after
   upgrades. It needs all four of them running.
   Two-factor login for `root@pam` is not in the repository: set the WebAuthn settings
   (Datacenter → Options, ID `pve.int.sebastianyue.de`) and register the YubiKeys and new
   recovery keys again in the web UI.

10. Rebuild identity-server, see [above](#identity-server-lost-rebuild-it).

11. Verify as in phase 7.

## Known gaps

Ranked by how likely each is to hurt.

1. **No application-consistent database dumps.** Nine services run a database —
   authentik, homeassistant, homepage, immich, nextcloud, paperless_ngx,
   porchboard, roundcube, vaultwarden — and nothing in this repository runs `pg_dump`. ZFS snapshots of a running
   Postgres datadir are crash-consistent; Postgres usually replays its WAL and comes up
   clean. *Usually* is carrying real weight there, and the failure surfaces during a
   restore. A pre-snapshot dump per service into its own dataset is cheap insurance.
2. **Nothing checks the emergency kit.** Every path above routes through it, and nothing
   notices when it is missing or older than the vaults. With a stale kit, a workstation loss
   and an NFS server loss on the same day is unrecoverable.
3. **Proxmox host configuration is barely captured** — only the internal storage bridge
   (`playbooks/proxmox_servers/setup-network.yml`), nfs-server's shutdown hookscript, the
   nightly snippet sync and the dns-server → nfs-server → identity-server → podman-server startup order
   (`playbooks/proxmox_servers/nfs-server-hook.yml`) and the firewall
   (`playbooks/proxmox_servers/firewall.yml`, `vm-address-filter.yml`). `vmbr0`, the storage definitions, two-factor
   login and the rest of `/etc/pve` are not. The VMs are restored from weekly `vzdump`
   dumps or rebuilt from scripts; the hypervisor underneath them cannot be.
4. **The restore has never been tested.** Everything above is reasoning about the system,
   not a transcript of a drill that worked.

## Testing it

There is no second environment to rehearse in, so use a throwaway VM from
[scripts/create-cloudimage-proxmox-vm.sh](../scripts/create-cloudimage-proxmox-vm.sh):
restore a production dataset from the offsite copy onto it, start the service against it,
confirm the data is real. That exercises the offsite pull, the encryption key and the mount
layout — the three things most likely to be wrong. Give the VM an inventory of its own, with
its own addresses: anything run with `inventories/production` acts on production.

Two cheaper checks worth running first, because they fail more often than the ZFS side:

```bash
# the kit really does reconstruct the inventory
age -d -o /dev/shm/inv.bundle /media/usb/inv.bundle.age
git clone /dev/shm/inv.bundle /dev/shm/inv-check
uv run ansible-vault view /dev/shm/inv-check/production/group_vars/nfs_servers/vault.yml > /dev/null && echo OK
rm -rf /dev/shm/inv.bundle /dev/shm/inv-check

# the dataset really is in the backup set
ssh <nfs-server> zfs get -H -o value zfs_autobackup:backup-kubernetes kubernetes/inventory
```

Do the full drill once now, to convert this document from a plan into a procedure. Then
once a year, and after any change to the pool layout or the backup jobs.
