# Workflow: Adding a New Service

How a new containerised service is added to this repo. Every service follows the same
shape: an inventory group, a `group_vars` directory, a k8s pod manifest template, and a
playbook that stitches the shared roles together.

Reference implementations:

- **Stateless, internal domain** — [playbooks/bentopdf/bentopdf.yml](../playbooks/bentopdf/bentopdf.yml)
- **Stateful + secrets + external domain** — [playbooks/immich/immich.yml](../playbooks/immich/immich.yml)
- **Extra config files pushed into NFS mounts** — [playbooks/homepage/deploy_config.yml](../playbooks/homepage/deploy_config.yml)

New services run on podman-server. authentik, vaultwarden and netcup are not examples to
copy: they run on identity-server, which is kept to the login services on purpose, and use
its addresses and certificate.

Naming: `<service>` is the inventory group / `group_vars` directory name and uses
snake_case (`paperless_ngx`). `<app>` is the podman/systemd unit name and uses kebab-case
(`paperless-ngx`). The variable prefix must match `<service>`'s directory name, otherwise
Ansible will not auto-load the vars for hosts in that group.

---

## 0. Collect the inputs

Before writing anything, know:

| Input | Notes |
|---|---|
| Service + app name | see naming above |
| Container image(s) | pin the registry, e.g. `docker.io/…` |
| Container port | the port the app listens on inside the pod |
| Host port | must be unique across all services — see step 1 |
| Domain | internal (`dns_zone.internal`) or external (`dns_zone.external`) |
| Persistent storage | if none, skip the ZFS/NFS plays entirely |
| Secrets | anything sensitive goes into `vault.yml`, never `env.yml` |

## 1. Pick a free host port

```bash
grep -rhn "upstream_port\|upstream_server_port" inventories/*/group_vars/*/env.yml | sort
```

Take a port that is not in the list. Host ports are bound on `127.0.0.1` and only reached
through the nginx reverse proxy.

## 2. Register the name

### Internal domains

Internal names are served by BIND from `dns_zone.internal.records` in
[inventories/production/group_vars/all/env.yml](../inventories/production/group_vars/all/env.yml).
Add an A record pointing at the podman server:

```yaml
      - { name: "<service>", type: "A", value: "{{ podman_server_lan_address }}" }
```

Apply with [playbooks/dns_servers/setup-dns-zones.yml](../playbooks/dns_servers/setup-dns-zones.yml).

### External domains

HTTPS from the internet arrives at identity-server, which only passes on names it knows.
**A public name that is missing from the list below is refused**, and it is not in the
certificate either. In `group_vars/all/env.yml`,
add `<service>.{{ root_domain }}` to `podman_server_public_names`. The certificate, the
forwarding, the public DNS record, the expiry alert and the name's LAN address
(`dns_split_horizon_zones`) all come from this list. With the LAN address, LAN clients
reach the app directly and not through the router.

Then run, in this order:

| Playbook | Why |
|---|---|
| `playbooks/netcup/netcup.yml --tags deploy-app` | creates the public DNS record |
| `playbooks/dns_servers/setup-dns-zones.yml` | the name on the LAN |
| `playbooks/identity_servers/certificates.yml` | issues podman-server's certificate again with the new name and sends it there; takes about 15 minutes |
| `playbooks/identity_servers/https-entry.yml` | passes the name on to podman-server |
| `playbooks/monitoring/setup-host-metrics.yml --limit identity_server` and `playbooks/monitoring/monitoring.yml --tags podman-user-setup,grafana-provisioning,podman-kube-start` | watches the certificate |

Paths that only the LAN may use (`nginx_lan_only_locations`) still work: podman-server gets
the client's real address along with the connection.

## 3. Register the inventory group

In `inventories/production/hosts.ini`, append:

```ini
[<service>:children]
nfs_servers
podman_servers
```

A stateless service has nothing on `nfs_servers` and can leave it out.

## 4. Create `group_vars/<service>/env.yml`

`inventories/production/group_vars/<service>/env.yml`:

```yaml
---
# Domain(s) for <Service>
<service>_domain: <service>.{{ dns_zone.internal.name }}
<service>_upstream_server: "127.0.0.1"
<service>_upstream_port: <host-port>

<service>_app_name: <app>
<service>_user: <app>
<service>_user_home: "/home/{{ <service>_user }}"
<service>_k8s_root_path: "{{ <service>_user_home }}/k8s"
<service>_k8s_manifest_path: "{{ <service>_k8s_root_path }}/deployment/<app>.yml"
<service>_storage_root: "{{ <service>_k8s_root_path }}/storage"

# Only for services with persistent storage
<service>_fast_dataset_root: kubernetes-fast/<app>
<service>_dataset_root: kubernetes/<app>

<service>_datasets:
  <volume-name>:
    zfs:
      dataset: "{{ <service>_fast_dataset_root }}/<path>"
      owner: 0
      group: 0
    nfs:
      client_mount_point: "{{ <service>_storage_root }}/<volume-name>"
```

Dataset rules:

- **Pool choice** — `kubernetes-fast/…` (SSD) for databases, indexes and app state;
  `kubernetes/…` for bulk media and archives.
- **`server`, `nfs.allowed_hosts` and `nfs.options`** are left out: the first two come from
  `service_nfs_server` and `service_nfs_client` in the group vars of the server the service
  runs on, the mount options from `roles/storage/nfs`. Set `nfs.allowed_hosts` only when
  another machine mounts the dataset too, and then list the storage network's address as
  well (paperless's consume share does). Use addresses for the servers, never
  hostnames: an export that names a host stops matching whenever nfs-server
  cannot resolve it. podman-server keeps a single NFSv4 connection to
  nfs-server, so one dataset mounted by name over the LAN either fails to mount
  or, if it is the first at boot, drags every other mount onto the LAN, where
  their exports refuse it.
- **`zfs.owner` / `zfs.group`** are the UID/GID *inside the container*. The
  `storage/zfs-nfs` and `storage/nfs` roles translate them to host UIDs via
  `podman_subuid_start + uid - 1`. `0` is a special case and maps to the podman user's own
  UID. So a container running as `999` (mariadb) gets `owner: 999`.
- **The dict key is the pod volume name.** It must match the `volumes:` entry name in the
  k8s template, since the template loops over `k8s_nfs_mounts`.
- **`generate_k8n_volume: false`** on a dataset that is mounted on the host but should not
  become a pod volume (see the `netcup` group vars).
- **`mode.directory`** overrides the default `0755` when needed.

## 5. Create the vault (only if the service has secrets)

In the **Playbook Runner** dashboard the service offers **Create vault** while no
`vault.yml` exists — click it to run `ansible-vault create` (command palette:
*Playbook Runner: Create Vault*).

The button only appears once the `group_vars` directory exists, so step 4 must come first. Define a single
dict inside the vault:

```yaml
<service>_podman_secrets:
  admin_token: "…"
  database_root_pw: "…"
```

These keys become the `secretKeyRef` keys in the pod manifest. Never put secret values in
`env.yml`, and never commit a decrypted vault.

The manifest is written with its diff shown, so a secret belongs in it only as a
`secretKeyRef`, also when it is part of a longer value (`socialaccount_providers` in
`playbooks/paperless_ngx/paperless-ngx.yml` is an example). A task that writes a secret into
any other file needs `diff: false`, or `--diff` prints it.

## 6. Create the k8s pod manifest

`playbooks/<service>/templates/k8s/deployment.yml.j2` — the path is fixed, because
`podman/deploy-app` templates `src: k8s/deployment.yml.j2` relative to the calling
playbook.

```yaml
apiVersion: v1
kind: Pod
metadata:
  annotations:
    io.containers.autoupdate: registry
  labels:
    app: {{ <service>_app_name }}
  name: {{ <service>_app_name }}
spec:
  restartPolicy: always
  containers:
    - name: <container-name>
      image: <registry>/<image>:<tag>
      env:
        - name: TZ
          value: Europe/Berlin
        - name: SOME_SECRET
          valueFrom:
            secretKeyRef:
              name: {{ <service>_app_name }}
              key: <vault-key>
      ports:
        - containerPort: <container-port>
          hostPort: {{ <service>_upstream_port }}
          hostIP: 127.0.0.1 # nginx is the only client; drop it only if others connect directly
      volumeMounts:
        - mountPath: /data
          name: <volume-name>
        - mountPath: /etc/localtime
          name: etc-localtime
          readOnly: true
  volumes:
    - hostPath:
        path: /etc/localtime
        type: File
      name: etc-localtime
{% for mount_name, mount_config in k8s_nfs_mounts.items() %}
{% if generate_k8n_volume is not defined or generate_k8n_volume %}
    - hostPath:
        path: {{ mount_config.nfs.client_mount_point }}
        type: Directory
      name: {{ mount_name }}
{% endif %}
{% endfor %}
```

Notes:

- `k8s_nfs_mounts` is set by `podman/deploy-app` from `app_datasets` — do not reference
  `<service>_datasets` directly in the template.
- The `secretKeyRef` `name:` is always the app name, matching the secret created by
  `podman/secrets`.
- `io.containers.autoupdate: registry` is set once for the whole pod and
  covers every container in it. The `podman-auto-update.timer` that
  `podman/kube-unit` enables pulls each one daily. Registry mode only follows
  the digest behind the tag that is already there, so the tag decides how far
  an image can move: pin every image to a release line (`postgres:18`,
  `gotenberg:8`), never `:latest`. See
  [image-update-strategy.md](image-update-strategy.md).
- Drop the volumes loop entirely for stateless services.

## 7. Create the playbook

`playbooks/<service>/<app>.yml`. Plays in order:

1. **User and storage** — import
   [service-user-storage.yml](../playbooks/podman_servers/service-user-storage.yml), which
   creates the user (`podman/user`), hands its IDs to the NFS server, creates the datasets
   there (`storage/zfs-nfs`) and mounts them (`storage/nfs`):

   ```yaml
   - name: User and storage
     ansible.builtin.import_playbook: ../podman_servers/service-user-storage.yml
     vars:
       service_user: "{{ <service>_user }}"
       service_user_uid: "{{ <service>_user_uid | default('') }}"
       service_user_gid: "{{ <service>_user_gid | default('') }}"
       service_user_subid_start: "{{ <service>_user_subid_start | default('') }}"
       service_datasets: "{{ <service>_datasets }}"
   ```

   Put no tags on the import. A service on identity-server also sets
   `service_hosts: identity_servers`. A stateless service has a play with the role
   `podman/user` instead, as `playbooks/bentopdf/bentopdf.yml` does.
2. **Deploy via Podman** (`podman_servers`) — role `podman/deploy-app` with `app_name`,
   `app_user`, `app_k8s_manifest_path`, and optionally `app_datasets` /
   `app_podman_secrets`. Renders the manifest, creates the podman secret, writes the
   `.kube` quadlet unit, reloads the user daemon and restarts the pod. If the playbook
   writes files the pod reads at startup, set `app_start: false` and restart the systemd
   *user* unit after them, tagged `deploy-app` and `podman-kube-start`, as
   `playbooks/vaultwarden/vaultwarden.yml` does.
3. **Configure nginx** (`podman_servers`) — role `nginx-reverse-proxy` with
   `nginx_upstream_server: "{{ <service>_upstream_server }}:{{ <service>_upstream_port }}"`,
   and `nginx_domain`. The certificate follows from the domain; only a service on
   identity-server sets the three SSL paths itself, as `playbooks/vaultwarden/vaultwarden.yml`
   does.

Tag every task so partial runs work. The established tags:

| Tag | Covers |
|---|---|
| `podman-user-setup` | user creation, subuid mapping, fact propagation |
| `create-zfs-datasets` | ZFS datasets + NFS exports on the NFS server |
| `create-nfs-mounts` | fstab entries + mounts on the podman server |
| `deploy-app` | manifest, secrets, quadlet unit, restart of the pod |
| `nginx-reverse-proxy` | vhost generation and nginx reload |
| `podman-kube-start` | restart of the pod only |

A task under a tag of its own that needs `podman_user_uid` looks it up with the role
`podman/deploy-app`, `tasks_from: user-uid`, as the `shared-mailboxes` tag in
`playbooks/dovecot/dovecot.yml` does.

### nginx extras

`roles/nginx-reverse-proxy` accepts optional vars set on the role import:
`client_max_body_size`, `proxy_headers` (overrides the default block),
`extra_definitions` (raw nginx config emitted above the server block, e.g. a
`map $http_upgrade …` for websockets), `extra_params`, `custom_headers`,
`nginx_upstream_ssl`, `nginx_log_query_strings: false` (for an app that takes a
credential in the URL), and the security headers listed in
[roles/nginx-reverse-proxy/defaults/main.yml](../roles/nginx-reverse-proxy/defaults/main.yml).

If those are not enough, the app can bring a whole vhost of its own: put it in the
playbook's `templates/` directory and name it in `nginx_vhost_template`, as
[playbooks/nextcloud/nextcloud.yml](../playbooks/nextcloud/nextcloud.yml) does. It is
tested and rolled back like any other.

### Connections to the LAN or to other services

Service users reach the internet, DNS and the host's nginx (443). Everything else on
the host, the LAN and the storage network is refused, for a new service too. If it
needs such a connection, add it to `podman_egress_host_exceptions` (another service's
port on this host) or `podman_egress_lan_exceptions` in
`group_vars/podman_servers/env.yml` and run `playbooks/podman_servers/egress-filter.yml`.

## 8. Deploy and verify

Run the service's playbook against `production` from the **Playbook Runner** dashboard — ▶ on the
playbook card, which asks for confirmation because production runs are guarded
(`playbookRunner.confirmProduction`).

The vault password is asked for interactively unless a password file is configured via
`playbookRunner.vaultPasswordFiles` / `playbookRunner.vaultPasswordFilePattern`.

Iterate on a subset with ⚙ (*Playbook Runner: Run Playbook with Options…*), which prompts for
tags, `--limit`, verbosity, `--check` and `--diff` — e.g. the tag
`deploy-app`.

Verify on the podman server:

```bash
sudo -u <app> XDG_RUNTIME_DIR=/run/user/$(id -u <app>) systemctl --user status <app>
sudo -u <app> XDG_RUNTIME_DIR=/run/user/$(id -u <app>) journalctl --user -u <app> -f
sudo -u <app> XDG_RUNTIME_DIR=/run/user/$(id -u <app>) podman ps
curl -I https://<service>.<zone>
```

## Checklist

- [ ] Free host port chosen
- [ ] Internal name: DNS A record added and zone applied
- [ ] Public name: in `podman_server_public_names`, and the playbooks of step 2 run
- [ ] `[<service>:children]` group in the relevant `hosts.ini`
- [ ] `group_vars/<service>/env.yml` with `<service>_`-prefixed vars
- [ ] `group_vars/<service>/vault.yml` with `<service>_podman_secrets` (if needed)
- [ ] `playbooks/<service>/templates/k8s/deployment.yml.j2`
- [ ] `playbooks/<service>/<app>.yml` with tagged plays
- [ ] Dataset keys match pod volume names
- [ ] `zfs.owner`/`zfs.group` match the container's runtime UID
- [ ] Egress exception added, if it connects to the LAN or another service's port
- [ ] Deployed and reachable through nginx

