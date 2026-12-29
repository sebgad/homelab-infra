# Podman image builder

The `sebgad/*` images (`porchboard`, `nextcloud-fpm-alpine-updated`,
`nginx-stable-alpine-updated`, `vaultwarden-alpine-updated`, see [image-update-strategy.md](image-update-strategy.md))
are rebuilt daily on a VM of their own. The VM builds them, pushes them to Docker Hub,
scans the published images with trivy, sends a summary to the monitoring InfluxDB and
powers itself off.

- Playbook: [playbooks/podman_image_builder/podman-image-builder.yml](../playbooks/podman_image_builder/podman-image-builder.yml)
- Collector: [playbooks/podman_image_builder/files/podman-images-report.py](../playbooks/podman_image_builder/files/podman-images-report.py)
- Dashboard: [podman-image-builds.json.j2](../playbooks/monitoring/templates/grafana/dashboards/podman-image-builds.json.j2), "Image builds and scans" in Grafana
- Alerts: [image-build-alerts.yaml.j2](../playbooks/monitoring/templates/grafana/alerting/image-build-alerts.yaml.j2)
- Build scripts: [github.com/sebgad/podman-images](https://github.com/sebgad/podman-images)
- Settings: `podman_image_builder_*` in `inventories/<env>/group_vars/podman_image_builder_servers/`

## A day on the VM

The Proxmox host starts the VM at 22:00 (`podman-image-builder.timer` on pve, which
this repository does not manage yet). From there, all system units on the VM:

| When | Unit | What |
| --- | --- | --- |
| boot + 1 min | `podman-images-build.timer` | starts the build, which first pulls in the next two |
| | `podman-images-upgrade.service` | `apt-get update` and `unattended-upgrade`, no reboot |
| | `podman-images-sync.service` | clones podman-images, or resets it to `origin/main` |
| | `podman-images-build.service` | `create-podman-images.sh` with rootless podman |
| after the build | `podman-images-report.service` | sends the results to InfluxDB, whether the build succeeded or not |
| boot + 90 min | `podman-images-poweroff.timer` | powers the VM off, finished or not |

The other images only upgrade packages. `porchboard` compiles a patched HyCanvas
from source and runs its tests, and sets the size of the VM: 4 GB of memory and 2 cores.
A build limited to 1.4 GB fails. With 3 GB and one Ryzen 3600 core it takes 10 minutes,
plus the download of the base images.

The Proxmox firewall limits the VM to its own address, see
[the address filter](storage-network.md#the-address-filter). After giving it a new address
or NIC, run `playbooks/proxmox_servers/vm-address-filter.yml` while the VM is up.

To keep the VM up for maintenance, stop the poweroff timer first:

```bash
sudo systemctl stop podman-images-poweroff.timer
```

## Build, push, scan

`create-podman-images.sh` runs `build.sh`, `push.sh` and `check.sh` in each image
directory. A failing step skips the rest of that image, so a broken build is never
pushed and never scanned. The other images still run, and the script exits non-zero.

On the VM it runs with `REPORT_DIR` set to a new directory per run,
`~/trivy-reports/<YYYY-MM-DDTHHMMSS>/`, with `~/trivy-reports/latest` pointing at it:

| File | Written by | Holds |
| --- | --- | --- |
| `<image>.status` | `create-podman-images.sh` | `build=`, `push=`, `check=`, each `ok`, `failed` or `skipped` |
| `<image>.trivy.json` | `check.sh` → `scan-image.sh` | trivy's full JSON report on the **published** image |

Run directories are kept for `podman_image_builder_reports_keep_days` (30). trivy's
vulnerability database is cached in `~/.cache/trivy`, so it is not downloaded on
every run. Outside the VM, without `REPORT_DIR`, `check.sh` prints trivy's usual
table, as it always has.

## What reaches InfluxDB

`podman-images-report` writes one point per image and run to the measurement
`podman_image_build`, tagged `image` and `host`, timestamped when that image
finished:

| Field | Type | Meaning |
| --- | --- | --- |
| `ok` | int | 1 if no step failed and, when the check ran, its report was readable |
| `build`, `push`, `check` | string | `ok`, `failed` or `skipped` |
| `scan_ok` | int | 1 if the trivy report was there and readable |
| `critical`, `high`, `medium`, `low`, `unknown` | int | findings by severity |
| `critical_fixable`, `high_fixable` | int | of those, the ones with a fixed version |
| `fixable_ids` | string | the fixable CRITICAL/HIGH IDs, comma-separated, at most 40 |
| `secrets` | int | secrets trivy found in the image |
| `digest` | string | digest of the scanned image |

The severity fields are only written when the scan succeeded, so a failed scan
shows up as empty, not as zero findings. A finding counts once per ID, package
and installed version, even when trivy lists it under several targets.

The full CVE list stays in the JSON on the VM. InfluxDB holds counts, plus the
fixable IDs as one string, so the dashboard can name what a rebuild would fix
without a series per CVE.

The write uses `podman_image_builder_influxdb_token` from the builder's vault: an
InfluxDB API token with **write access to the monitoring bucket only**. It is in
`/etc/podman-images-report.env` on the VM, readable by root only. systemd reads it
before the report drops to the builder user.

## Alerts

| Rule | Fires when |
| --- | --- |
| Image build did not succeed | an image's last `ok` is 0, **or** no image has reported in the lookback |
| Image has fixable CRITICAL/HIGH vulnerabilities | an image's last `critical_fixable + high_fixable` is above 0 |

The lookback is `monitoring_grafana_image_build_max_age_hours` (default 50). The VM
runs once a day, so one missed run is tolerated and the second one alerts. A failed
build leaves the previously published image in place, so the vulnerability rule
then keeps reporting the last scan of that image, which is the one still being
served.

Findings without a fixed version are on the dashboard but do not alert: there is
nothing to do but wait for upstream.

## When something is red

Start the VM, stop the poweroff timer (above), then on the VM:

```bash
journalctl -u podman-images-build.service -u podman-images-report.service -b -1
cat ~/trivy-reports/latest/*.status
```

`-b -1` is the previous boot, the one that ran the build; drop it if the build has
run since this boot. To re-send the last run after fixing the InfluxDB side:

```bash
sudo systemctl start podman-images-report.service
```

## Setting it up

1. Create an InfluxDB API token with write access to the `monitoring` bucket only, and
   a Docker Hub access token with Read & Write scope.
2. Put both in `inventories/<env>/group_vars/podman_image_builder_servers/vault.yml`
   as `podman_image_builder_influxdb_token` and `podman_image_builder_registry_token`.
3. Run `playbooks/podman_image_builder/podman-image-builder.yml`.
4. Run `playbooks/monitoring/monitoring.yml` with
   `--tags podman-user-setup,grafana-provisioning,podman-kube-start`. The dashboard is
   picked up within a minute. The new alert file and contact point need the Grafana
   restart.
