# Identity Server VM Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move Authentik, Vaultwarden and the dynamic DNS pod to their own VM, which also takes all incoming HTTPS.

**Architecture:** nginx on `identity-server` reads the hostname of each TLS connection. It serves its own names locally and passes podman-server's public names on, still encrypted, to port 8443 there. NFS for the new VM runs over its own bridge. Traffic is rerouted before any app moves, so each move only changes where a pod runs.

**Tech Stack:** Ansible, Proxmox (`qm`), Ubuntu 26.10, nginx 1.30 with `libnginx-mod-stream`, rootless podman, acme.sh, ZFS/NFS, Telegraf, Grafana.

**Spec:** [../specs/2026-12-27-identity-server-vm-design.md](../specs/2026-12-27-identity-server-vm-design.md)

## Global Constraints

- **Claude never runs `ansible-playbook` (except `--syntax-check`), never changes hosts, and never reads vaults or keys.** Steps marked **Operator** are the user's. Claude hands over the exact command in fish syntax and waits for the result.
- **Two git repositories.** `inventories/` is private and has its own; everything else is public. Real addresses and the domain go only into the inventory.
- VM: ID 112, 2 vCPUs, 3 GB RAM, 16 GB disk on `local-lvm` with `discard=on`, no `cicustom` snippet, no vzdump job. It takes over the address of the old `authentik-server`.
- User IDs, GIDs and subordinate ranges stay as pinned in the inventory.
- Never start a database pod before checking that its files are mounted.
- Every run that touches storage or `deploy-app` includes the tag `podman-user-setup`.
- Check each task with `uv run ansible-lint <changed files>` (0 failures) and `uv run ansible-playbook --syntax-check -i inventories/production/hosts.ini <playbook>`. No apostrophes in free-form `shell` tasks.

## Review Focus

| Condition | Expected | Pinned in |
| --- | --- | --- |
| Internet client sends a public hostname in TLS but an internal `Host` header | 421, never the internal page | Task 1 |
| Real client address lost between the two nginx servers | LAN-only pages stay closed to the internet | Tasks 1, 6 |
| Pushed certificate is truncated, has the wrong key or an unknown name | Old certificate stays in use, drop is moved aside, unit fails visibly | Task 4 |
| Moved app starts while its share is not mounted | Playbook stops before starting the pod | Task 8 |
| Old app is retired while a share is still mounted in its home | Playbook refuses to delete anything | Task 8 |

## Shared names

All in `inventories/production/group_vars/`. Later tasks use exactly these.

| Variable | File | Value |
| --- | --- | --- |
| `PODMAN_SERVER_PUBLIC_NAMES` | `all` | the apex, `nextcloud`, `immich`, `paperless-ngx`, `homeassistant`, `homeassistant-grafana`, `monitoring` |
| `IDENTITY_SERVER_PUBLIC_NAMES` | `all` | `authentik`, `vaultwarden` |
| `IDENTITY_NAMES_NOT_MOVED` | `all` | starts as both names above, ends as `[]` |
| `PODMAN_SERVER_LAN_ADDRESS`, `IDENTITY_SERVER_LAN_ADDRESS` | `all` | plain addresses |
| `HTTPS_PASSTHROUGH_PORT` | `all` | `8443` |
| `IDENTITY_STORAGE_NETWORK` | `all` | same shape as `STORAGE_NETWORK`: bridge `vmbr2`, no `proxmox` address, members `nfs_server` and `identity_server` |
| `IDENTITY_NFS_SERVER`, `IDENTITY_NFS_CLIENT` | `all` | the two plain addresses from it |
| `nginx_https_listen` | `podman_servers` | `["443 ssl", "[::]:443 ssl"]` |
| | `identity_servers` | `["127.0.0.1:8443 ssl proxy_protocol"]` |
| `nginx_public_https_listen` | `podman_servers` | `["8443 ssl proxy_protocol"]` |
| | `identity_servers` | `[]` |
| `nginx_proxy_protocol_from` | `podman_servers` / `identity_servers` | `IDENTITY_SERVER_LAN_ADDRESS` / `127.0.0.1` |

---

## Phase 0: before the VM

### Task 0: Free space on the Proxmox host

- [ ] **Step 1 (Operator):** add `discard=on` to the disks of VMs 105, 109 and 110, reboot the Proxmox host outside backup times, then run `sudo fstrim -av` in each VM and `sudo zpool trim -w kubernetes-fast` on nfs-server.
- [ ] **Step 2 (Operator):** `pvesm status --storage local-lvm`. Expected: at least 24 GiB available. **Stop here if not.**

### Task 1: nginx listeners and hostname forwarding

**Files:**
- Modify: `roles/nginx-reverse-proxy/defaults/main.yml`, `roles/nginx-reverse-proxy/templates/nginx-site.conf.j2`, `playbooks/nextcloud/templates/webserver/nextcloud.conf.j2`, `playbooks/podman_servers/templates/{impressum,default-server}.conf.j2`, `playbooks/podman_servers/reverse-proxy.yml`
- Create: `playbooks/podman_servers/templates/{nginx.conf,proxy-protocol.conf}.j2`, `playbooks/identity_servers/templates/{https-entry,default-server}.conf.j2`
- Test: `tests/https-entry/run.sh`

**Interfaces:**
- Produces: `nginx_https_listen` (list of `listen` values, role default `["443 ssl", "[::]:443 ssl"]`) and `nginx_public_https_listen` (role default `[]`), the latter rendered only when `lan_only` is false. `nginx.conf.j2` takes `nginx_stream_enabled` (default `false`).

- [ ] **Step 1: Write the test.** `run.sh` renders the real templates with `uv run ansible localhost -m ansible.builtin.template` and test variables (domain `ex.test`, a self-signed certificate), and starts two `docker.io/library/nginx:stable` containers on a throwaway podman network. `LAN_SUBNET` is a `/28` of that network, so a client outside the `/28` counts as the internet. Backends are `return 200` servers that echo `X-Real-IP`. It removes its containers on exit and asserts:

| Request | From the internet | From the LAN |
| --- | --- | --- |
| public app name via identity | 200, real client address | 200, real client address |
| `vaultwarden` via identity | 200, real client address | same |
| `vaultwarden/admin` via identity | 403 | 200 |
| internal name via identity | TLS failure (curl exit 35) | TLS failure |
| no hostname via identity | TLS failure | TLS failure |
| TLS name `nextcloud`, `Host:` internal, via identity | 421 | 421 |
| TLS name `vaultwarden`, `Host:` internal, via identity | 421 | 421 |
| 8443 on podman-server without PROXY header | TLS failure | TLS failure |
| internal name on podman-server :443 | 403 | 200 |

- [ ] **Step 2:** Run `bash tests/https-entry/run.sh`. Expected: FAIL, templates missing.
- [ ] **Step 3: Implement.** Replace the hard-coded 443 `listen` lines in the four vhost templates with loops over the two lists. Move the inline `nginx.conf` to `nginx.conf.j2` without other changes, plus `stream { include /etc/nginx/stream.d/*.conf; }` when `nginx_stream_enabled`. The parts the prototype settled:

```nginx
# https-entry.conf.j2, in stream{}: unknown names go to the local nginx, whose
# default server rejects them, so they never reach podman-server.
map $ssl_preread_server_name $https_backend {
{% for name in PODMAN_SERVER_PUBLIC_NAMES + IDENTITY_NAMES_NOT_MOVED %}
    {{ name }} {{ PODMAN_SERVER_LAN_ADDRESS }}:{{ HTTPS_PASSTHROUGH_PORT }};
{% endfor %}
    default 127.0.0.1:8443;
}
server {
    listen 443;
    listen [::]:443;
    ssl_preread on;
    proxy_protocol on;
    proxy_connect_timeout 5s;
    proxy_pass $https_backend;
}

# proxy-protocol.conf.j2, in conf.d/ on both servers
set_real_ip_from {{ nginx_proxy_protocol_from }};
real_ip_header proxy_protocol;

# default server on both 8443 listeners
ssl_reject_handshake on;
return 421;
```

- [ ] **Step 4:** Run the test again. Expected: all assertions pass.
- [ ] **Step 5:** Render each podman-server vhost with `nginx_public_https_listen: []` and diff against the output of the old template. Expected: identical, so deploying it changes nothing yet.
- [ ] **Step 6:** Lint, syntax check, commit: `Let nginx vhosts listen behind another nginx`.

### Task 2: A second storage bridge

**Files:**
- Rename: `playbooks/proxmox_servers/setup-network.yml` → `storage-network.yml`; create a new `setup-network.yml`
- Modify: `playbooks/proxmox_servers/templates/storage-bridge.j2`, `playbooks/nfs_servers/setup-services.yml`, inventory `all/env.yml`

**Interfaces:**
- Produces: `storage-network.yml` takes `storage_network` (a dict shaped like `STORAGE_NETWORK`) and `storage_netplan_id` (string). Tags stay `storage-bridge`, `storage-nic`, `storage-guest`.

- [ ] **Step 1:** Add the shared variables from the table above to the inventory.
- [ ] **Step 2:** In `storage-network.yml`, replace `STORAGE_NETWORK` with `storage_network`. The netplan file and interface ID come from `storage_netplan_id`. The guest play runs on `nfs_servers:podman_servers:identity_servers` and ends for hosts whose key is not in `storage_network.vms`. The final link check runs on whichever member is not nfs-server.
- [ ] **Step 3:** `setup-network.yml` imports it twice: with `STORAGE_NETWORK` and ID `storage` (keeps `/etc/netplan/60-storage.yaml` and `storage0` unchanged), and with `IDENTITY_STORAGE_NETWORK` and ID `storage-identity`.
- [ ] **Step 4:** Next to the podman-server rule in `setup-services.yml`, allow `IDENTITY_NFS_CLIENT` to reach `IDENTITY_NFS_SERVER` on TCP 2049 (tag `ufw`).
- [ ] **Step 5:** Render `storage-bridge.j2` and the netplan content for the first network. Expected: identical to the output before the change.
- [ ] **Step 6:** Lint, syntax check, commit in both repositories: `Support a second storage bridge`.

## Phase 1: build the VM

### Task 3: identity-server

**Files:**
- Create: `playbooks/identity_servers/{identity-server-sites,firewall,https-entry}.yml`, inventory `identity_servers/env.yml`
- Modify: `playbooks/podman_servers/{setup-system,egress-filter}.yml`, `playbooks/podman_servers/templates/podman-egress-filter.nft.j2`, `playbooks/monitoring/setup-telegraf.yml`, `playbooks/proxmox_servers/nfs-server-hook.yml`, inventory `hosts.ini`, `all/env.yml`, `podman_servers/env.yml`, `monitoring/env.yml`

**Interfaces:**
- Produces: group `identity_servers` with host `identity_server`; `podman_egress_lan_shared` (list of `{address, port, comment}`, open to every service user); `podman_egress_checks` as a group variable; `podman_monitor_users` (this host's users) and `podman_monitor_all_users` (all).

- [ ] **Step 1: Inventory.** Replace the `authentik-server` host, DNS record and egress entry with `identity-server`. Set `PROXMOX_VMIDS.identity_server: 112` and add the group to `[monitoring:children]`. All other DNS names stay unchanged.
- [ ] **Step 2: Shared playbooks.** `setup-system.yml`, `egress-filter.yml` and `setup-telegraf.yml` run on `podman_servers:identity_servers`. Packages `cockpit`, `cockpit-podman` and `pcp`, and masking `pmproxy`, move behind `server_admin_packages` (empty on the new VM).
- [ ] **Step 3: Egress filter.** Render `podman_egress_lan_shared` before the Home Assistant LAN rule. On identity-server it holds podman-server on 443, and the check runs as `vaultwarden` against `IDENTITY_NFS_SERVER`. On podman-server it stays empty until Task 7.
- [ ] **Step 4: Monitoring lists.** `podman_monitor_users` is chosen by group. `service-alerts.yaml.j2`, `overview.json.j2` and `services.json.j2` use `podman_monitor_all_users`; `podman_monitor.py.j2` and `setup-telegraf.yml` keep the per-host list. For now identity-server's list is empty, so rendered alerts and dashboards must not change.
- [ ] **Step 5: Firewall.** `firewall.yml` (tag `ufw`): deny incoming by default; allow 443 from anywhere, 80 from `LAN_SUBNET`, 636 from the LDAPS clients, 22 from `ADMIN_HOSTS`.
- [ ] **Step 6: Entry.** `https-entry.yml` installs `nginx` and `libnginx-mod-stream`, renders Task 1's templates, runs `nginx -t`, then reloads. Until Task 4 it uses a self-signed certificate in place of missing files.
- [ ] **Step 7: Start order.** dns-server 1, nfs-server 2, identity-server 3 (`up=30`), podman-server 4.
- [ ] **Step 8:** Lint, syntax check, commit in both repositories: `Add identity-server`.
- [ ] **Step 9 (Operator):** create the key `~/.ssh/id_ed25519_identity-server`, copy its public half to the Proxmox host, and create the VM there:

```fish
qm clone 12000 112 --name identity-server --full --storage local-lvm
qm set 112 --cores 2 --memory 3072 --onboot 1 --ciuser identity-server --sshkeys /root/identity-server.pub
qm set 112 --ipconfig0 ip=<address>/24,gw=<router> --nameserver <dns-server>
qm set 112 --scsi0 "$(qm config 112 | sed -n 's/^scsi0: //p'),discard=on"
qm disk resize 112 scsi0 16G
qm start 112
```

- [ ] **Step 10 (Operator):** run, in this order: `dns_servers/setup-dns-zones.yml`; `proxmox_servers/setup-network.yml`; `proxmox_servers/nfs-server-hook.yml`; `nfs_servers/setup-services.yml --tags ufw`; `identity_servers/identity-server-sites.yml`. The egress filter follows in Task 8, because its check needs a service user.
- [ ] **Step 11: Check over SSH:** `ss -ltn` shows only 22, 80, 443 and loopback ports; the `vmbr2` interface has its address. `curl` with an unknown name fails the handshake.

## Phase 2: certificates

### Task 4: Issue on identity-server, push to podman-server

**Files:**
- Create: `playbooks/identity_servers/certificates.yml`, `playbooks/podman_servers/certificate-drop.yml`, `playbooks/podman_servers/files/cert-install.sh`
- Modify: `roles/acme-certificate/{defaults,tasks}/main.yml`, `playbooks/dovecot/dovecot.yml`, inventory `all/env.yml`, `authentik/env.yml`, `vaultwarden/env.yml`
- Test: `tests/cert-install.sh`

**Interfaces:**
- Produces: role variable `acme_alt_names` (list, default `[]`, one extra `-d` each). `cert-install.sh` reads `CERT_INCOMING`, `CERT_ROOT` and `CERT_ALLOWED` (space-separated directory names).
- Drop format: `<incoming>/<name>/{privkey,fullchain,cert,ca}.pem`, then an empty `ready` file, sent last.

- [ ] **Step 1: Write the test** with temporary directories and `openssl` certificates:
  - valid drop: files installed (`privkey.pem` 0640, others 0644), `post_install.sh` run once, drop removed, exit 0
  - key does not match, truncated `fullchain.pem`, expired certificate, name not in `CERT_ALLOWED`, or a symlink in the drop: installed files unchanged, hook not run, drop moved to `rejected/`, exit 1
  - one bad and one good drop: the good one is installed, exit 1
  - no `ready` file: ignored, exit 0
- [ ] **Step 2:** Run `bash tests/cert-install.sh`. Expected: FAIL, script missing. Implement it; expected: PASS.
- [ ] **Step 3: Receiving side.** `certificate-drop.yml` creates the system user `certdrop`, whose only key is limited to identity-server's address and to `rrsync -wo` on the incoming directory. A systemd path unit watches for `*/ready` and starts the install service as root. UFW allows 22 from `IDENTITY_SERVER_LAN_ADDRESS`.
- [ ] **Step 4: Issuing side.** `certificates.yml` issues, with the push as `post_install.sh` where marked:

| Certificate directory | Extra names | Pushed |
| --- | --- | --- |
| `authentik.<domain>` | `vaultwarden.<domain>` | no |
| `<domain>` | the rest of `PODMAN_SERVER_PUBLIC_NAMES` | yes |
| `*.int.<domain>` | – | yes |
| `podman-server.int.<domain>` | – | yes |
| `mail.int.<domain>` | – | yes |

- [ ] **Step 5: Paths.** `DNS_ZONE.external.ssl_*` point to the `<domain>` directory instead of the wildcard's. Authentik and Vaultwarden get `login_ssl_certificate_dir`, which stays on the old wildcard until they move. The `*.<domain>` block leaves `default-server.conf.j2`.
- [ ] **Step 6:** Remove the `acme-certificate` import from `dovecot.yml`; its hook stays. `acme.yml` stays until Task 12, because the old wildcard is still in use.
- [ ] **Step 7:** Lint, syntax check, commit: `Issue certificates on identity-server`.
- [ ] **Step 8 (Operator):** add `NETCUP_API_KEY`, `NETCUP_API_PASSWORD` and `NETCUP_CID` to the `identity_servers` vault. Run `certificate-drop.yml`, then `certificates.yml`. Re-render the vhosts of Nextcloud, Immich, Paperless, Home Assistant and monitoring (`--tags nginx-reverse-proxy`), and `reverse-proxy.yml --tags impressum,default-server`.
- [ ] **Step 9: Check from the desktop** with `openssl s_client`: every public name on podman-server serves the new certificate, and dovecot on 993 serves the new `mail.int` one.
- [ ] **Step 10 (Operator):** on podman-server, turn off acme.sh renewal for every certificate except `*.<domain>` (`acme.sh --remove -d <name>`), so the two servers do not both write to `/srv/certs`.

### Task 5: Certificate expiry alert

**Files:**
- Modify: `playbooks/monitoring/templates/host-metrics-telegraf.conf.j2`, `playbooks/monitoring/monitoring.yml`, `docs/server-metrics.md`
- Create: `playbooks/monitoring/templates/grafana/alerting/certificate-alerts.yaml.j2`

- [ ] **Step 1:** On `identity_servers`, add `inputs.x509_cert` (hourly) for every name in both public lists on 443, `home.int.<domain>:443` and `mail.int.<domain>:993`. Task 9 adds `authentik.<domain>:636`.
- [ ] **Step 2:** The alert `certificate-expiring` fires per source when `expiry` is below 14 days (1209600 seconds), or when a source has sent nothing for 3 hours. Same mail address and structure as `service-alerts.yaml.j2`.
- [ ] **Step 3:** Load the rule in a throwaway Grafana and InfluxDB with one value at 13 days and one at 15. Expected: only the first fires.
- [ ] **Step 4:** Lint, commit: `Alert before a certificate expires`. **Operator:** run `setup-telegraf.yml` and `setup-host-metrics.yml` with `--limit identity_server`, then `monitoring.yml` with the tags that deploy the alerting files.

## Phase 3: take over incoming HTTPS

### Task 6: Switch the entry point

**Files:** Modify `playbooks/podman_servers/reverse-proxy.yml`, inventory `podman_servers/env.yml`

- [ ] **Step 1:** Set `nginx_public_https_listen` and `nginx_proxy_protocol_from` for podman-server. Add a UFW rule: `HTTPS_PASSTHROUGH_PORT` from `IDENTITY_SERVER_LAN_ADDRESS` only. Commit: `Accept forwarded HTTPS from identity-server`.
- [ ] **Step 2 (Operator):** run `reverse-proxy.yml` first, then the `nginx-reverse-proxy` tag of all public apps, Authentik and Vaultwarden included.
- [ ] **Step 3: Check from the desktop** with `curl --resolve <name>:443:<identity-server>`: every public name answers, an internal name fails the handshake, and podman-server's access log shows the desktop's address. **Do not go on if it shows identity-server's.**
- [ ] **Step 4 (Operator):** point the router's port 443 forward to identity-server.
- [ ] **Step 5 (Operator), from a phone on mobile data:** all public apps load; `/admin` on Vaultwarden returns 403; the access log shows the phone's public address.

Undo: point the router's forward back to podman-server.

## Phase 4: reach the login names through identity-server

### Task 7: DNS, egress and `hostAliases`

**Files:** Modify the `k8s/deployment.yml.j2` of nextcloud, immich, homeassistant, paperless_ngx, monitoring, dovecot, roundcube and porchboard; inventory `all/env.yml`, `podman_servers/env.yml`

- [ ] **Step 1:** Point the split-horizon records of `authentik` and `vaultwarden` to identity-server. Set `podman_egress_lan_shared` on podman-server to identity-server on 443, and add a matching entry to `podman_egress_checks`.
- [ ] **Step 2:** Remove the `authentik` name from `hostAliases` in the eight manifests. Nextcloud and Porchboard keep their other names. Update the comments there and at `DNS_SPLIT_HORIZON_ZONES`.
- [ ] **Step 3:** Render all eight manifests. Expected: valid YAML, and the only difference is the alias.
- [ ] **Step 4:** Commit in both repositories: `Reach authentik through identity-server`.
- [ ] **Step 5 (Operator):** run `egress-filter.yml --limit podman_server`, then `setup-dns-zones.yml`. Then redeploy one app at a time with `--tags podman-user-setup,deploy-app,podman-kube-start`, starting with Porchboard, and log in to each before the next.

Undo: revert the commit and redeploy the app.

## Phase 5: move the apps

### Task 8: Retire playbook, then move Vaultwarden

**Files:**
- Create: `playbooks/podman_servers/retire-app.yml`
- Modify: `playbooks/vaultwarden/vaultwarden.yml`, `roles/podman/kube-unit/{defaults,tasks}/main.yml`, inventory `hosts.ini`, `all/env.yml`, `vaultwarden/env.yml`, `monitoring/env.yml`, `identity_servers/env.yml`

**Interfaces:**
- Produces: `retire-app.yml -e retire_app=<user>`, limited to `vaultwarden`, `authentik` and `netcup`. Without tags: stop the pod, remove its `.kube` unit, disable the vhost, unmount every share under `/home/<user>` and remove the `fstab` lines. Tag `purge` (never by default): remove podman secrets, vhost file, user and subordinate ranges.
- Produces: `kube_unit_podman_monitor` (default `true`, `false` on identity-server).

- [ ] **Step 1:** Write `retire-app.yml`. `purge` first asserts that `findmnt -rn -o TARGET` lists nothing under `/home/<user>` and that the pod is gone, and fails otherwise.
- [ ] **Step 2: Test it in a disposable systemd container** with a fake user and a bind mount. Expected: with the mount present, `purge` fails and the files behind it still exist; without it, the user is gone.
- [ ] **Step 3:** Point `vaultwarden.yml` and its inventory group to `identity_servers`, with `allowed_hosts` and `server` from `IDENTITY_NFS_*`, and `login_ssl_certificate_dir` on the `authentik.<domain>` directory. Before `podman-kube-start`, add a task that fails unless a `PG_VERSION` file exists under the mounted database share.
- [ ] **Step 4:** Remove `vaultwarden` from `IDENTITY_NAMES_NOT_MOVED` and move it to identity-server's `podman_monitor_users`.
- [ ] **Step 5:** Lint, syntax check, commit in both repositories: `Move Vaultwarden to identity-server`.
- [ ] **Step 6 (Operator): prepare, with the app still running.** `vaultwarden.yml --tags podman-user-setup`, then `egress-filter.yml --limit identity_server`. Pull the app's images as its user on identity-server, so the download does not add to the downtime. On podman-server, write a `pg_dump` of the database to a file only root can read.
- [ ] **Step 7 (Operator): move.** On nfs-server, take the snapshot after the first command.

```fish
ansible-playbook -i inventories/production/hosts.ini playbooks/podman_servers/retire-app.yml -e retire_app=vaultwarden --ask-vault-password
# on nfs-server: sudo zfs snapshot -r kubernetes-fast/vaultwarden@pre-identity-server
ansible-playbook -i inventories/production/hosts.ini playbooks/vaultwarden/vaultwarden.yml \
  --tags podman-user-setup,create-zfs-datasets,create-nfs-mounts,deploy-app,nginx-reverse-proxy,podman-kube-start \
  -e set_ownership=false -e set_permissions=false --ask-vault-password
ansible-playbook -i inventories/production/hosts.ini playbooks/identity_servers/https-entry.yml --ask-vault-password
```

- [ ] **Step 8: Check.** `exportfs -s` on nfs-server lists Vaultwarden only for identity-server, backup copies included. **Operator:** unlock the vault in the browser and on a phone, change an entry, and see it on the other device.

Undo: stop the pod on identity-server, revert both commits, then run the same playbook tags again. The data stays in place.

### Task 9: Move Authentik and LDAPS

**Files:** Modify `playbooks/authentik/authentik.yml`, `playbooks/identity_servers/certificates.yml`, inventory as in Task 8

- [ ] **Step 1:** Repeat Task 8's steps 3 to 5 for `authentik` (`database` share). `authentik_ldaps_cert_source` becomes the `authentik.<domain>` directory; the hook and the wait for the served fingerprint stay. Add `authentik.<domain>:636` to Task 5's sources. Commit: `Move Authentik to identity-server`.
- [ ] **Step 2 (Operator):** dump, retire, snapshot and deploy as in Task 8, adding the tag `acme-certificate`.
- [ ] **Step 3 (Operator), on the desktop:** keep a root shell open. In the sssd configuration, change the LDAP address to `ldaps://authentik.<domain>:636` and restart sssd. **Do not clear its cache.** Expected: `journalctl -u sssd` shows "Backend is online".
- [ ] **Step 4 (Operator):** log in with a second factor to Nextcloud, Immich, Paperless, Home Assistant, both Grafanas, Roundcube, Porchboard and Vaultwarden, and to the mailbox from Thunderbird.

### Task 10: Move the dynamic DNS pod

**Files:** Modify `playbooks/netcup/netcup.yml`, inventory as in Task 8

- [ ] **Step 1:** Repeat Task 8's steps 3 to 5 for `netcup`, without vhost, database check and `IDENTITY_NAMES_NOT_MOVED`. `config.php` becomes mode 0600. Commit: `Move the dynamic DNS pod to identity-server`.
- [ ] **Step 2 (Operator):** retire and deploy. Expected: the pod's log shows a successful update, and it still does after the next nightly address change.

## Phase 6: finish

### Task 11: Documentation

**Files:** Modify `README.md`, `docs/{disaster-recovery,storage-network,new-service-workflow}.md`, `.claude/agents/new-service.md`, `CLAUDE.md`

- [ ] **Step 1:** `disaster-recovery.md`: identity-server is rebuilt, not restored. List the order: Task 3's `qm` commands, `identity-server-sites.yml`, `certificates.yml`, then the three apps, before podman-server's apps.
- [ ] **Step 2:** `new-service-workflow.md` and the `new-service` agent: a public app needs its name in `PODMAN_SERVER_PUBLIC_NAMES`, then `certificates.yml` and `https-entry.yml`. Without that it only works on the LAN.
- [ ] **Step 3:** `storage-network.md`: the second bridge and why it exists. `README.md` and `CLAUDE.md`: the new host and its playbooks. Commit: `Document identity-server`.

### Task 12: Final checks and cleanup

At least two weeks after Task 10. **Nothing in this task can be undone.**

- [ ] **Step 1 (Operator): the spec's checks that are still open.** As root on podman-server, add identity-server's `vmbr2` address to the `vmbr1` interface and try to mount the Vaultwarden share. Expected: it fails; remove the address again. Then force one renewal and check the pushed copy, and reboot the Proxmox host. Everything has to come up without help.
- [ ] **Step 2:** Remove `acme.yml` and its import, the old wildcard's leftovers, `PODMAN_SERVER_LDAPS_CLIENTS` from podman-server's rules, and the now empty `IDENTITY_NAMES_NOT_MOVED`. Change podman-server's UFW rule for 443 from anywhere to `LAN_SUBNET`, and delete the old 443 and 636 rules. Commit: `Remove login services from podman-server`.
- [ ] **Step 3 (Operator):** on podman-server, revoke the old wildcard with `acme.sh --revoke -d "*.<domain>"`, then remove acme.sh, its timer and the wildcard's directory.
- [ ] **Step 4 (Operator):** create a new Netcup API key next to the old one, of the same kind (the dynamic DNS pod cannot use the 64 character REST keys). Put it into the vault of `netcup` only, and remove the Netcup credentials from `identity_servers`, `nfs_servers` and `podman_servers`: the first two belong to the group `netcup`, and their own vaults would win. Rerun `certificates.yml`, `nfs_servers/setup-acme.yml` and `netcup.yml`; acme.sh would only save the new key with the next certificate, so the role writes it. Test the key with a forced dynamic DNS update; a forced renewal does not use it, because Let's Encrypt accepts an earlier check of the name again. Then delete the old key.
- [ ] **Step 5 (Operator):** run `retire-app.yml --tags purge` once each for `vaultwarden`, `authentik` and `netcup`, and `reverse-proxy.yml --tags ufw`. Delete the `@pre-identity-server` snapshots, and the database dumps if they are still there.
- [ ] **Step 5b (Operator):** after the purge, replace the secrets podman-server held, because its VM backups still contain them: Vaultwarden's admin token, database password, SSO client secret and Yubico key, Authentik's database, LDAP and mail passwords. Check first what a new Authentik `secret_key` changes for the apps' logins.
- [ ] **Step 6:** Check with `sudo`-free commands over SSH that podman-server has no `authentik`, `vaultwarden` or `netcup` user, mount or listener left.
