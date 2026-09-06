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

(Or point at the equivalent row in the Homelab VS Code extension, which is the
usual way — see the README.)

Say which tags are needed and why, and call out anything else in the working
tree that the same tags would pick up, so the run can be scoped or stashed
first.

Read-only investigation on the hosts over SSH (reading logs, `podman ps`,
`podman inspect`, `systemctl --user status`) is fine and expected — that is how
problems get diagnosed. Changing live state is not.

## Tags worth knowing

Most app playbooks under `playbooks/` follow the same shape and expose:

| Tag | What it does |
| --- | --- |
| `podman-user-setup` | Creates the per-app rootless podman user |
| `create-zfs-datasets` | ZFS datasets and NFS exports on the NFS server |
| `create-nfs-mounts` | fstab entries and mounts on the podman server |
| `deploy-app` | Renders the k8s manifest and the `.kube` quadlet unit |
| `podman-kube-unit` | Just the quadlet unit (subset of `deploy-app`) |
| `nginx-reverse-proxy` | The vhost in front of the app |
| `podman-kube-start` | Restarts the app's user systemd unit |

`deploy-app` runs the shared `roles/podman/deploy-app` role, so uncommitted
changes to that role or to `roles/podman/kube-unit` ship along with any app
deployed under that tag.
