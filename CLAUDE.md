# homelab-infra

## Never run playbooks against production

The vaults are password protected, so `ansible-playbook` runs against
`inventories/production` cannot succeed unattended anyway — but more
importantly, deploying is the operator's call, not Claude's.

**Do not run `ansible-playbook`.** When a change is ready, hand back the exact
command instead: the playbook path, the inventory, and the tags that scope the
run to just what changed. For example:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/authentik/authentik.yml \
  --tags deploy-app,podman-kube-start --ask-vault-password
```

(Or point at the equivalent row in the Playbook Runner VS Code extension, which is the
usual way — see the README.)

Say which tags are needed and why, and call out anything else in the working
tree that the same tags would pick up, so the run can be scoped or stashed
first.

Read-only investigation on the hosts over SSH (reading logs, `podman ps`,
`systemctl --user status`) is fine and expected — that is how problems get
diagnosed. Changing live state is not.

## Never read secrets

Not even during a read-only audit, and not even when the secret would answer the
question outright. Knowing that a credential exists is enough; its value never
needs to reach the transcript.

That covers vault contents (**do not decrypt a vault** to inspect it, and never
print what is inside one), `podman inspect` and any other dump of a container's
environment — the pods take their secrets from the vault as env, so a full
`inspect` spills keys, tokens and SMTP passwords — and the columns in an app's
database that hold password hashes, OAuth client secrets, token keys,
TOTP/static/WebAuthn device keys, certificate private keys or session data.

When querying an app database on a host, select explicit non-secret columns —
never `SELECT *` or `to_jsonb(row)` on a table that carries secrets. To check a
secret is set, test `IS NOT NULL` or its length rather than reading it. To learn
which secret lives where, read [docs/nextcloud-secrets.md](docs/nextcloud-secrets.md)
and the unencrypted `inventories/<env>/group_vars/<group>/env.yml`, not the
ciphertext beside it.

## Tags worth knowing

Most app playbooks under `playbooks/` follow the same shape and expose:

| Tag | What it does |
| --- | --- |
| `podman-user-setup` | Creates the per-app rootless podman user |
| `create-zfs-datasets` | ZFS datasets and NFS exports on the NFS server |
| `create-nfs-mounts` | fstab entries and mounts on the server the app runs on |
| `deploy-app` | Renders the k8s manifest and the `.kube` quadlet unit, then restarts the pod |
| `podman-kube-unit` | Just the quadlet unit (subset of `deploy-app`) |
| `nginx-reverse-proxy` | The vhost in front of the app |
| `podman-kube-start` | Restarts the app's user systemd unit |
| `ufw` | Firewall rules: the base set in `podman_servers/reverse-proxy.yml`, plus the ports dovecot, homeassistant, nextcloud and rustdesk publish themselves |

authentik, vaultwarden and netcup run on identity-server, everything else on
podman-server. Each has its own `setup-system.yml`, which may reboot it; other
playbooks for both take `--limit identity_server` or `--limit podman_server`. A
change to `PODMAN_SERVER_PUBLIC_NAMES` needs
`playbooks/identity_servers/certificates.yml` and then `https-entry.yml`.

The user and storage plays of the services are in
`playbooks/podman_servers/service-user-storage.yml`, so a change there reaches every
service. The storage tags and `deploy-app` set up the user as well; they do not need
`podman-user-setup` beside them.

`deploy-app` runs the shared `roles/podman/deploy-app` role, so uncommitted
changes to that role or to `roles/podman/kube-unit` ship along with any app
deployed under that tag.
