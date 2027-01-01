# homelab-infra

Ansible automation for a self-hosted homelab: containerised services running as
rootless Podman pods, with their persistent data on ZFS datasets exported over NFS
from another server, internal DNS from BIND, TLS from ACME, and
Telegraf/InfluxDB/Grafana watching all of it. Logins and passwords run on a small
server of their own, which is also the only one the internet reaches.

It is a real deployment rather than a reference architecture, so it is opinionated
in places. The parts specific to *my* deployment — domain, addresses, credentials —
are not in this repository; see [Inventories](#inventories-not-in-this-repository).

## Layout

```
playbooks/<service>/     one directory per service: playbook, templates, files
roles/                   the shared building blocks the playbooks compose
inventories/<env>/       git-ignored: hosts.ini + group_vars per environment
docs/                    how the non-obvious subsystems work
scripts/                 Proxmox VM and Raspberry Pi provisioning, and the VS Code extension
ansible.cfg              roles_path, editor for `ansible-vault edit`
requirements.yml         the two collections beyond ansible.builtin
.ansible-lint/.yamllint  lint rules, see Linting
```

There is no top-level site playbook. A service is deployed by running its own
playbook — `playbooks/nextcloud/nextcloud.yml` — against an environment.

## Host groups

| Group | Runs |
| --- | --- |
| `podman_servers` | the service pods, nginx reverse proxy |
| `nfs_servers` | ZFS pools, NFS exports, snapshot/backup/offsite jobs |
| `dns_servers` | BIND, serving the internal zone |
| `identity_servers` | entry point for HTTPS from the internet, which it passes on to podman-server without decrypting it; Authentik, Vaultwarden and the dynamic DNS updater; issues all certificates |
| `spotify` | a Raspberry Pi as a Spotify Connect endpoint, on bare metal |
| `podman_image_builder_servers` | a VM that boots daily, builds and pushes the `sebgad/*` images from [podman-images](https://github.com/sebgad/podman-images), and powers itself off |
| `proxmox_servers` | the hypervisor itself: the host-internal storage bridge, the hookscript that unmounts nfs-server's storages before nfs-server stops and the nightly snippet sync that must not delete it, vzdump backups, the daily check that reboots the VMs together when one needs it, and unattended Debian security updates |

Services are inventory groups too — `[nextcloud:children]` pulls in both
`nfs_servers` and `podman_servers`, because deploying one touches both. `authentik`,
`vaultwarden` and `netcup` pull in `identity_servers` instead of `podman_servers`.

## How a service is deployed

Every service playbook is the same five-stage pipeline, composed from roles:

1. **`podman/user`** on the podman server — creates the service's unprivileged
   user and registers its UID and subuid range as facts.
2. **Fact propagation** — those values are pushed to the NFS server. This is the
   load-bearing step: a rootless container's files are owned by a *subuid*, so
   the dataset on the other machine has to be chowned to the mapped ID, not the
   one the container thinks it is using.
3. **`storage/zfs-nfs`** on the NFS server — creates the datasets with that
   ownership and sets `sharenfs` scoped to the podman server's address on the
   host-internal storage network.
4. **`storage/nfs`** on the podman server — mounts them from the NFS server's
   address on that network ([docs/storage-network.md](docs/storage-network.md)).
5. **`podman/deploy-app`** — renders a Kubernetes pod manifest, creates any
   Podman secrets from the vault, and starts it as a systemd **user** unit via
   `podman kube play` (`podman/kube-unit`).

Steps 1 to 4 are the same for every service and live in
[service-user-storage.yml](playbooks/podman_servers/service-user-storage.yml), which the
service playbooks import.

Then **`nginx-reverse-proxy`** writes the vhost. The certificates are shared:
identity-server obtains them with **`acme-certificate`** and sends podman-server its own
([certificate-drop.yml](playbooks/podman_servers/certificate-drop.yml)), so podman-server
holds neither the DNS credentials nor a certificate for the login services.

Adding a service means following that shape — [docs/new-service-workflow.md](docs/new-service-workflow.md)
walks it end to end.

### Tags

Re-running a whole playbook to change one thing is slow. The common tags:

| Tag | Does |
| --- | --- |
| `podman-user-setup` | user, UID, subuid |
| `create-zfs-datasets` | datasets and NFS exports |
| `create-nfs-mounts` | client-side mounts |
| `deploy-app` | manifest, secrets, unit, then a restart of the pod |
| `podman-kube-start` | restart the pod only |
| `nginx-reverse-proxy` | vhost only |

## Running it

Either from the command line:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/nextcloud/nextcloud.yml --vault-password-file scripts/vault-password.sh
```

The script gets the vault password from a YubiKey; `--ask-vault-password` works without one
([docs/admin-access.md](docs/admin-access.md)).

…or from the **Playbook Runner** VS Code extension
([sebgad/vscode-playbook-runner](https://github.com/sebgad/vscode-playbook-runner)),
which is the usual way. It
discovers environments, services, playbooks and vaults from the filesystem — no
paths are configured — and gives each a ▶ to run, a ⚙ for tags/limit/check/diff,
and a row that opens `ansible-vault edit` in a terminal of its own. Production
rows are red and ask before running.

`ansible.cfg` is read from the working directory and its `roles_path` is
relative, so run everything from the repository root.

## Inventories (not in this repository)

`inventories/` is git-ignored. It holds `hosts.ini` and, per group,
`group_vars/<group>/env.yml` (plain configuration) and `vault.yml`
(ansible-vault encrypted secrets) — which together are the domain, the DNS zone,
every host address, every SSH user and every credential. None of that belongs in
a public repository, and the encrypted vaults least of all: published ciphertext
is an offline cracking target forever.

To use these playbooks you supply your own, shaped like this:

```
inventories/production/
├── hosts.ini
└── group_vars/
    ├── all/env.yml              root_domain, dns_zone, lan_subnet, shared_cert_directory, admin_ssh_keys
    ├── all/vault.yml            admin_ansible_private_key
    └── <service>/
        ├── env.yml              <service>_domain, _user, _datasets, _upstream_port, …
        └── vault.yml            ansible-vault encrypted
```

Names in `env.yml` are expressed through `dns_zone.internal.name` and
`root_domain` rather than written out, so one variable moves a deployment to a
different domain.

How that directory is itself backed up and restored — and the deadlock you get if
it is stored only inside the homelab it describes — is
[docs/disaster-recovery.md](docs/disaster-recovery.md).

## Documentation

| | |
| --- | --- |
| [disaster-recovery.md](docs/disaster-recovery.md) | what has to survive, and the order to rebuild in |
| [new-service-workflow.md](docs/new-service-workflow.md) | adding a service, step by step |
| [storage-network.md](docs/storage-network.md) | NFS over the host-internal bridge, and why the client keeps one connection |
| [zfs-snapshot-monitoring.md](docs/zfs-snapshot-monitoring.md) | snapshot age as a metric |
| [zfs-backup-job-monitoring.md](docs/zfs-backup-job-monitoring.md) | whether the backup jobs actually ran |
| [podman-pod-network-monitoring.md](docs/podman-pod-network-monitoring.md) | per-pod network counters |
| [admin-access.md](docs/admin-access.md) | the YubiKey for the vault password and the admin logins, and how to replace each key |
| [diagnostics-account.md](docs/diagnostics-account.md) | the read-only account Claude looks into the servers with |
| [spotify-relay.md](docs/spotify-relay.md) | the Spotify Connect endpoint on a Raspberry Pi, from flashing the card |
| [nextcloud-secrets.md](docs/nextcloud-secrets.md) | which Nextcloud password lives where, and which ones can be rotated |
| [nextcloud-postgres-migration.md](docs/nextcloud-postgres-migration.md) | moving the Nextcloud database from MariaDB to PostgreSQL |
| [vaultwarden-postgres-migration.md](docs/vaultwarden-postgres-migration.md) | moving the Vaultwarden database from MariaDB to PostgreSQL |
| [paperless-postgres-18-upgrade.md](docs/paperless-postgres-18-upgrade.md) | upgrading a Postgres major version, and the PGDATA move in the 18 image |
| [image-update-strategy.md](docs/image-update-strategy.md) | how images are pinned, and how updates are decided and applied |
| [podman-image-builder.md](docs/podman-image-builder.md) | the VM that rebuilds the `sebgad/*` images daily, scans them with trivy and reports to Grafana |

## Requirements

Debian/Ubuntu hosts, ZFS on the storage server, Podman ≥ 4 with `podman kube play`
and systemd user units, and `ansible-core` on the control node. VMs are provisioned
from cloud images with the scripts in [scripts/](scripts/) against Proxmox, and
Raspberry Pis are written headless with
[scripts/rpi-install-lite.sh](scripts/rpi-install-lite.sh).

Beyond `ansible.builtin` the playbooks use `community.general` (ufw, timezone, zfs)
and `ansible.posix` (mount, sysctl, authorized_key). The full `ansible` package
ships both; on a control node with only `ansible-core`:

```bash
ansible-galaxy collection install -r requirements.yml
```

## Linting

```bash
uvx --with ansible-core ansible-lint     # no install needed
```

`.ansible-lint` and `.yamllint` hold the rules. Two things are switched off
permanently, because they describe conventions this repo does not follow: roles
are namespaced by subsystem (`roles/podman/user`) rather than flat snake_case,
and the shared roles take generic parameters (`app_name`, `datasets`) because
every service passes into them.

Everything else is enforced: a finding fails the run. The few deliberate
exceptions are marked on the task itself with `# noqa: <rule>` and the reason
in a comment above it — mostly `no-handler`, where a `when: x is changed` task
has to run immediately rather than at the end of the play.

Do not run `ansible-lint --fix`. It round-trips every YAML file it parses —
reflowing quote style and `yes`/`no` across the repo, and rewriting
`.ansible-lint` and `.yamllint` themselves. Uncommitted churn under
`roles/podman/` also ships with the next `deploy-app` run, see
[CLAUDE.md](CLAUDE.md).

## Services

authentik · bentopdf · dovecot · homeassistant · homepage · immich ·
jellyfin · monitoring · netcup · nextcloud · ollama · paperless-ngx · porchboard ·
roundcube · rustdesk · spotify · vaultwarden

## License

No license is granted. Published to be read and borrowed from, not as a supported
product.
