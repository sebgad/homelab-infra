#!/usr/bin/env python3
"""Build the disaster-recovery emergency kit as one Markdown file.

Decrypts every vault of an inventory and writes its contents, the rendered
wg0.conf, the host table and the restore runbook into a single file. Anything
this repository cannot supply is written as the literal marker <tbd.>; fill
those in by hand (`grep -n 'tbd\\.' kit.md` lists them).

THE OUTPUT CONTAINS EVERY CREDENTIAL IN PLAIN TEXT. It is refused inside this
repository. Prefer piping it straight into age so it never touches a disk:

    uv run scripts/build-emergency-kit.py -o - | age -p -o /media/usb/kit.md.age

Run it from anywhere; the vault passphrase is prompted for once, or taken from
--vault-password-file / $ANSIBLE_VAULT_PASSWORD_FILE.

See docs/disaster-recovery.md for what the kit is for.
"""

from __future__ import annotations

import argparse
import getpass
import os
import re
import shlex
import subprocess
import sys
from datetime import datetime
from pathlib import Path
from typing import Any

import yaml
from ansible.constants import DEFAULT_VAULT_ID_MATCH
from ansible.errors import AnsibleError
from ansible.parsing.vault import VaultLib, VaultSecret

REPO = Path(__file__).resolve().parent.parent
TBD = "<tbd.>"
VAULT_MAGIC = b"$ANSIBLE_VAULT;"


def fence(text: str, lang: str = "") -> str:
    """Wrap text in a code fence longer than any backtick run inside it."""
    longest = max((len(run) for run in re.findall(r"`+", text)), default=0)
    ticks = "`" * max(3, longest + 1)
    return f"{ticks}{lang}\n{text.rstrip()}\n{ticks}"


def cell(value: object) -> str:
    """Format one table cell; empty or unresolved values become <tbd.>."""
    text = "" if value is None else str(value)
    if not text or "{{" in text:
        text = TBD
    return "`" + text.replace("|", "\\|").replace("`", "'") + "`"


def table(header: list[str], rows: list[list[object]]) -> str:
    lines = ["| " + " | ".join(header) + " |", "| " + " | ".join("---" for _ in header) + " |"]
    lines += ["| " + " | ".join(cell(c) for c in row) + " |" for row in rows]
    return "\n".join(lines)


def read_password(password_file: str | None) -> bytes:
    path = password_file or os.environ.get("ANSIBLE_VAULT_PASSWORD_FILE")
    if path:
        return Path(path).expanduser().read_bytes().strip()
    return getpass.getpass("Vault passphrase: ").encode()


def is_vault(path: Path) -> bool:
    with path.open("rb") as handle:
        return handle.read(len(VAULT_MAGIC)) == VAULT_MAGIC


def load_vaults(inventory: Path, password: bytes) -> dict[str, str]:
    """Return {path relative to group_vars: decrypted text}; all or nothing."""
    vault = VaultLib([(DEFAULT_VAULT_ID_MATCH, VaultSecret(password))])
    root = inventory / "group_vars"
    decrypted = {}
    for path in sorted(p for p in root.rglob("*") if p.is_file() and is_vault(p)):
        name = str(path.relative_to(root))
        try:
            decrypted[name] = vault.decrypt(path.read_bytes()).decode()
        except AnsibleError:
            # Deliberately no exception text: stay silent about the contents.
            sys.exit(f"error: could not decrypt {name}: wrong passphrase? Nothing was written.")
    if not decrypted:
        sys.exit(f"error: no vaults found under {root}")
    return decrypted


def load_yaml(text: str) -> dict[str, Any]:
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError:
        return {}
    return data if isinstance(data, dict) else {}


def load_env(inventory: Path) -> dict[str, dict[str, Any]]:
    """Return {group: parsed env.yml}."""
    return {
        path.parent.name: load_yaml(path.read_text())
        for path in sorted((inventory / "group_vars").glob("*/env.yml"))
    }


def parse_hosts(inventory: Path) -> list[dict[str, str]]:
    """Return the hosts of hosts.ini, each with its group and variables."""
    hosts = []
    group = None
    for raw in (inventory / "hosts.ini").read_text().splitlines():
        line = raw.strip()
        if not line or line[0] in "#;":
            continue
        if line.startswith("["):
            name = line.strip("[]")
            group = None if ":" in name else name
        elif group:
            alias, *assignments = shlex.split(line)
            variables = dict(a.split("=", 1) for a in assignments if "=" in a)
            hosts.append({"alias": alias, "group": group, **variables})
    return hosts


def playbook_var(relative: str, name: str) -> str | None:
    """Read a simple `name: value` assignment out of a playbook."""
    match = re.search(rf"^\s*{name}:\s*(\S+)", (REPO / relative).read_text(), re.MULTILINE)
    return match.group(1) if match else None


def git_head(path: Path) -> str:
    result = subprocess.run(
        ["git", "-C", str(path), "log", "-1", "--format=%h (%cs)"],
        capture_output=True, text=True, check=False,
    )
    return result.stdout.strip() or TBD


def render_wg(secrets: dict[str, Any], env: dict[str, dict[str, Any]]) -> str:
    """Render wg0.conf the way playbooks/nfs_servers/setup-network.yml does."""
    config = next(
        (e["NFS_SERVER_WIREGUARD_CONFIG"] for e in env.values() if "NFS_SERVER_WIREGUARD_CONFIG" in e),
        None,
    )
    if config is None:
        config = secrets.get("NFS_SERVER_WIREGUARD_CONFIG") or {}

    def conf(key: str) -> str:
        return str(config.get(key, TBD))

    def secret(key: str) -> str:
        return str(secrets.get(key, TBD))

    dns = config.get("wg_dns_server") or [TBD, TBD]
    return "\n".join([
        "[Interface]",
        f"PrivateKey = {secret('WG_PRIVATE_KEY')}",
        f"Address = {conf('wg_address_ipv4')},{conf('wg_address_ipv6')}",
        f"DNS = {dns[0]},{dns[1]}",
        f"DNS = {conf('wg_dns')}",
        "",
        "[Peer]",
        f"PublicKey = {secret('WG_PEER_PUBLIC_KEY')}",
        f"PresharedKey = {secret('WG_PRESHARED_KEY')}",
        f"AllowedIPs = {conf('wg_allowed_ips')}",
        f"Endpoint = {secret('WG_ENDPOINT')}",
        f"PersistentKeepalive = {conf('wg_persistent_keepalive')}",
    ])


def service_playbooks() -> list[str]:
    """Playbooks that deploy a single service, as paths relative to the repo."""
    found = []
    for directory in sorted((REPO / "playbooks").iterdir()):
        name = directory.name
        for candidate in (f"{name}.yml", f"{name.replace('_', '-')}.yml"):
            if (directory / candidate).is_file():
                found.append(f"playbooks/{name}/{candidate}")
                break
    return found


def service_users(env: dict[str, dict[str, Any]], secrets: dict[str, Any]) -> list[list[object]]:
    """One row per service whose playbook creates a rootless podman user."""
    podman_groups = [
        Path(p).parts[1] for p in service_playbooks() if "podman/user" in (REPO / p).read_text()
    ]
    rows: list[list[object]] = []
    for group in podman_groups:
        wanted = {f"{group}_user".lower(), f"{group.split('_')[0]}_user".lower()}
        sources = (env.get(group, {}), secrets)
        users = [v for src in sources for k, v in src.items() if k.lower() in wanted and isinstance(v, str)]
        rows.append([group, users[0] if users else TBD, TBD, TBD, TBD])
    return rows


RESTORE = r"""
## 7. How to restore

Commands are fish. Run Ansible from the repository root. Only phase 6 of this
order is routine; **phases 3 to 5 have never been rehearsed**, so read each step
before running it and confirm it in a drill, not during an outage.

### Phase 0: establish what survived

Restore only what is gone. Check first whether the live pools, the local
`backup` pool, the offsite host and the workstation still exist.

| Lost | Do |
| --- | --- |
| One dataset corrupted | `zfs rollback` to a snapshot on the live pool |
| One service broken | Stop the pod, restore its dataset from `backup/zfs-autobackup`, start it |
| podman-server only | Phases 2, 3 (UIDs), 4.3 and 6. No data restore |
| nfs-server | Phases 2 to 7 |
| Offsite host only | Rebuild the pool, then let the mirror re-establish |
| Proxmox host, HDD bay intact | "Proxmox host lost" at the end of this section, not the phases |

### Phase 1: fill in this file

Every `<tbd.>` above has to be resolved. The ZFS key and the vault passphrase
cannot be recreated: without them, stop and solve that first.

### Phase 2: rebuild a control node

Needs `git`, `uv`, `age`, and the SSH keys from section 3 in `~/.ssh` (mode 600).

```fish
git clone https://github.com/sebgad/homelab-infra.git
cd homelab-infra
uv sync
uv run ansible-galaxy collection install -r requirements.yml

age -d -o /tmp/inv.bundle /media/usb/inv.bundle.age
git clone /tmp/inv.bundle inventories
shred -u /tmp/inv.bundle
uv run ansible-vault view inventories/production/group_vars/all/vault.yml >/dev/null; and echo passphrase ok
```

If there is no `all/vault.yml`, test against `nfs_servers/vault.yml`. The bundle
restores `env.yml` and `hosts.ini`, which this file does not fully contain.

### Phase 3: rebuild the hosts

1. Install Proxmox with the address in section 1.
2. On Proxmox, create the template and the VMs with
   `scripts/create-cloudimage-proxmox-template.sh` and
   `scripts/create-cloudimage-proxmox-vm.sh`, using the VM IDs in section 5. Each
   VM needs the name and address from section 3. **DNS server first**: most names
   in `group_vars` resolve through it.
   Then create the storage bridge and its NICs, the shutdown hook and the start
   order. Both playbooks act on the VMs, so they have to exist by now:

   ```fish
   uv run ansible-playbook -i inventories/production/hosts.ini \
     playbooks/proxmox_servers/setup-network.yml --ask-vault-password
   uv run ansible-playbook -i inventories/production/hosts.ini \
     playbooks/proxmox_servers/nfs-server-hook.yml --ask-vault-password
   ```

3. On podman-server, **before any playbook touches it**, create every service user
   with the exact UID, GID and subuid range from section 6 and keep `/etc/subuid`
   sorted by start. The `podman/user` role would otherwise hand out new IDs in
   creation order, and the restored data would belong to nobody.

### Phase 4: configure, do not start services

Run each with `uv run ansible-playbook -i inventories/production/hosts.ini <playbook> --ask-vault-password`.

1. `playbooks/dns_servers/setup-bind9.yml`, then `playbooks/dns_servers/setup-dns-zones.yml`
2. `playbooks/nfs_servers/setup-system.yml`, `setup-network.yml`, `setup-users.yml`.
   Then create the pools `kubernetes`, `kubernetes-fast` and `backup` by hand, using
   the layout in section 4. The live pools are not encrypted. **If a pool's disks
   survived, import it with `zpool import -f` instead: creating it destroys the data.**
3. Put the ZFS key from section 1 at its `keylocation` on nfs-server, owner root,
   mode 400. **Never generate a new one**: that makes the offsite data permanently
   unreadable. Then run `playbooks/nfs_servers/setup-storage.yml`.
4. `playbooks/podman_servers/setup-system.yml`, `acme.yml`, `reverse-proxy.yml`.
   Certificates need no restore; `acme.yml` re-issues them through the netcup DNS API.

### Phase 5: restore the data, before anything starts

A service started against an empty dataset initialises a fresh database. Run this
on nfs-server as root.

The rebuilt server has a new root SSH key and the offsite host is not in the
inventory, so authorise it by hand: append `/root/.ssh/id_ed25519.pub` to
`authorized_keys` on the offsite host, using the credentials in section 1.

Replace every `<placeholder>` first; fish rejects them as redirections, so a
forgotten one fails instead of doing something. Bring the tunnel up and look at
what is there:

```fish
wg-quick up wg0
ip route add @@OFFSITE@@ dev wg0
ssh root@@@OFFSITE@@ zfs list -r -t filesystem @@TARGET@@
ssh root@@@OFFSITE@@ zfs list -t snapshot -o name -s creation -r @@TARGET@@ | tail
```

Pull back the raw stream, then copy it into the live pools. Take the exact dataset
paths from the listing above; these are the shape of the commands, not a verified
transcript. `kubernetes-fast` is the same again.

```fish
ssh root@@@OFFSITE@@ zfs send -w -R <offsite-dataset>/kubernetes@<snapshot> \
  | zfs recv -F backup/zfs-autobackup/kubernetes

zfs get -r -o name,value encryptionroot backup/zfs-autobackup/kubernetes | head
zfs load-key -L <keylocation> backup/zfs-autobackup/kubernetes

zfs send -R backup/zfs-autobackup/kubernetes@<snapshot> | zfs recv -F kubernetes
```

A raw receive can make the received dataset its own encryption root, which is why
its key is loaded explicitly. Afterwards check `mountpoint`, `canmount` and
`sharenfs` against `group_vars/<service>/env.yml`, and run `zfs mount -a`. Check
that a restored dataset's numeric owners match section 6.

Before leaving, take the tunnel down: `ip route del @@OFFSITE@@ dev wg0`, then
`wg-quick down wg0`. The backup job expects to manage it.

### Phase 6: start the services, one at a time

**Leave out `create-zfs-datasets`**: it runs `chown -R` over restored data. Verify one
service fully before starting the next.

```fish
uv run ansible-playbook -i inventories/production/hosts.ini <service playbook> \
  --tags podman-user-setup,create-nfs-mounts,deploy-app,nginx-reverse-proxy,podman-kube-start \
  --ask-vault-password
```

`podman-user-setup` is required in that list, or later tasks fail on undefined
facts. Add the `ufw` tag for dovecot, homeassistant, nextcloud and rustdesk: without
it the service runs but UFW silently drops its traffic.

Service playbooks:

@@PLAYBOOKS@@

### Phase 7: verify

- Deploy `playbooks/monitoring/monitoring.yml` and check the snapshot and backup-job dashboards.
- Confirm the backup timers are enabled and **the first new backup completes**.
- Walk every service on the homepage dashboard.
- Regenerate this kit and destroy the old one.

@@QMRESTORE@@
"""


def qmrestore_section() -> str:
    """The host-loss runbook, taken from the docs so the two cannot drift."""
    text = (REPO / "docs/disaster-recovery.md").read_text()
    match = re.search(r"^### Proxmox host lost:.*?(?=^## )", text, re.MULTILINE | re.DOTALL)
    if match is None:
        sys.exit("error: docs/disaster-recovery.md has no 'Proxmox host lost' section.")
    return match.group(0).strip()


def build(inventory: Path, vaults: dict[str, str]) -> str:
    env = load_env(inventory)
    hosts = parse_hosts(inventory)

    secrets: dict[str, Any] = {}
    for text in vaults.values():
        secrets.update(load_yaml(text))

    everything_env: dict[str, Any] = {}
    for data in env.values():
        everything_env.update(data)

    pve = next((h for h in hosts if h["group"] == "proxmox_servers"), {})
    offsite_address = everything_env.get("zfs_backup_offsite_address", TBD)
    offsite_target = playbook_var("playbooks/nfs_servers/setup-storage.yml", "zfs_backup_offsite_target") or TBD

    summary: list[list[object]] = [
        ["Ansible vault passphrase", TBD, "not stored anywhere in the repository"],
        ["ZFS key for backup/zfs-autobackup (contents)", TBD, "set by hand, see nfs-server"],
        ["ZFS keylocation and keyformat", TBD, "`zfs get keylocation,keyformat backup/zfs-autobackup`"],
        ["Offsite host address", offsite_address, "group_vars/nfs_servers/env.yml"],
        ["Offsite ZFS target", offsite_target, "playbooks/nfs_servers/setup-storage.yml"],
        ["Offsite host root credentials", TBD, "not in the repository"],
        ["Proxmox host address", pve.get("ansible_host"), "hosts.ini"],
        ["Proxmox root password", TBD, "not in the repository"],
        ["Location of inventory bundle (inv.bundle.age)", TBD, "created separately, see below"],
        ["Passphrase of the inventory bundle", TBD, "chosen when the bundle is made"],
    ]

    host_rows: list[list[object]] = [
        [h["alias"], h["group"], h.get("ansible_host"), h.get("ansible_user"),
         h.get("ansible_ssh_private_key_file"), TBD]
        for h in hosts
    ]

    network = everything_env.get("STORAGE_NETWORK") or {}
    addresses = network.get("addresses") or {}
    vmids = everything_env.get("PROXMOX_VMIDS") or {}
    network_rows: list[list[object]] = [
        ["Storage bridge", network.get("bridge")],
        ["Storage network", network.get("cidr")],
        *[[f"Storage address: {k}", v] for k, v in addresses.items()],
        *[[f"Proxmox VM ID: {k}", v] for k, v in vmids.items()],
    ]

    vault_sections = "\n\n".join(
        f"### {name}\n\n{fence(text, 'yaml')}" for name, text in vaults.items()
    )
    playbooks = "\n".join(f"- `{p}`" for p in service_playbooks())

    parts = [
        "# Homelab emergency kit",
        (f"Generated {datetime.now().astimezone():%Y-%m-%d %H:%M %Z} from `{inventory.name}`. "
        f"Repository `{git_head(REPO)}`, inventory `{git_head(inventory)}`."),
        ("> **This file contains every credential of the homelab in plain text.** Keep it only "
        "encrypted and only outside the homelab. Regenerate it whenever a vault changes. "
        f"Fields marked `{TBD}` are not known to the repository and must be filled in by hand."),
        "## 1. Key material and access\n\n" + table(["Item", "Value", "Source"], summary),
        "Inventory bundle, to be stored next to this file:\n\n" + fence(
            "git -C inventories bundle create /tmp/inv.bundle --all\n"
            "age -p -o /media/usb/inv.bundle.age /tmp/inv.bundle; and shred -u /tmp/inv.bundle",
            "fish",
        ),
        "## 2. /etc/wireguard/wg0.conf\n\nThe only route to the offsite host. Owner root, mode 600.\n\n"
        + fence(render_wg(secrets, env), "ini"),
        "## 3. Hosts and SSH keys\n\n"
        + table(["Host", "Group", "Address", "SSH user", "Key file", "Private key stored at"], host_rows),
        "## 4. ZFS pool layout\n\nBuilt by hand, not recorded in the repository.\n\n" + table(
            ["Pool", "Devices", "Log / cache", "Creation options"],
            [[pool, TBD, TBD, TBD] for pool in ("kubernetes", "kubernetes-fast", "backup")],
        ),
        "## 5. Network and VM IDs\n\n" + table(["Item", "Value"], network_rows),
        "## 6. Podman service users\n\n"
        "These IDs own the data on NFS and exist only on podman-server. To fill them in, run "
        "`getent passwd` and `cat /etc/subuid` there.\n\n"
        + table(["Service", "User", "UID", "GID", "subuid start"], service_users(env, secrets)),
        RESTORE.strip().replace("@@PLAYBOOKS@@", playbooks).replace("@@QMRESTORE@@", qmrestore_section())
        .replace("@@OFFSITE@@", str(offsite_address)).replace("@@TARGET@@", offsite_target),
        "## 8. Vault contents\n\n" + vault_sections,
    ]
    return "\n\n".join(parts) + "\n"


def write_output(text: str, output: str, force: bool) -> None:
    if output == "-":
        if sys.stdout.isatty():
            sys.exit("error: refusing to print secrets to a terminal; pipe it into age.")
        sys.stdout.write(text)
        return

    target = Path(output).expanduser().resolve()
    if target.is_relative_to(REPO):
        sys.exit(f"error: refusing to write plain-text secrets inside the repository: {target}")
    flags = os.O_WRONLY | os.O_CREAT | (os.O_TRUNC if force else os.O_EXCL)
    try:
        descriptor = os.open(target, flags, 0o600)
    except FileExistsError:
        sys.exit(f"error: {target} exists; use --force to replace it.")
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        handle.write(text)
    print(f"Wrote {target} (mode 600). It holds every secret in plain text.", file=sys.stderr)


def main() -> None:
    parser = argparse.ArgumentParser(description="Build the emergency kit as Markdown.")
    parser.add_argument("-o", "--output", required=True, help="target file, or - for stdout")
    parser.add_argument("-i", "--inventory", default=str(REPO / "inventories/production"),
                        help="inventory directory (default: production)")
    parser.add_argument("--vault-password-file", help="file holding the vault passphrase")
    parser.add_argument("--force", action="store_true", help="replace an existing output file")
    args = parser.parse_args()

    inventory = Path(args.inventory).expanduser().resolve()
    vaults = load_vaults(inventory, read_password(args.vault_password_file))
    write_output(build(inventory, vaults), args.output, args.force)


if __name__ == "__main__":
    main()
