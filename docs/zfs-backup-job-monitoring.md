# ZFS Backup Job Monitoring

Outcome of the zfs-autobackup jobs themselves — exit codes, timer state and the
state of the offsite target — shipped to the monitoring InfluxDB by the same Telegraf
instance that carries [ZFS snapshot monitoring](zfs-snapshot-monitoring.md).

- Backup scripts: [playbooks/nfs_servers/setup-storage.yml](../playbooks/nfs_servers/setup-storage.yml)
- Collector: [playbooks/monitoring/files/zfs-backup-job-metrics.py](../playbooks/monitoring/files/zfs-backup-job-metrics.py)
- Playbook: [playbooks/monitoring/setup-zfs-snapshot-monitoring.yml](../playbooks/monitoring/setup-zfs-snapshot-monitoring.yml)
- Settings: `monitoring_zfs_backup_*` in
  [inventories/production/group_vars/monitoring/env.yml](../inventories/production/group_vars/monitoring/env.yml)

Run from the **Playbook Runner** dashboard (▶ on the playbook card), in this order:

- `nfs_servers` → `setup-storage.yml`
- `monitoring` → `setup-zfs-snapshot-monitoring.yml`

Roll out `setup-storage.yml` first — until it has run there are no status files and
the job series stay empty.

The **Backups** dashboard in the monitoring Grafana shows all of this, together with the
snapshots: `playbooks/monitoring/templates/grafana/dashboards/backups.json.j2`. It calls a
copy *behind* when it lacks a snapshot that already existed 26 hours ago. The age alone says
nothing, because a dataset is only snapshotted when it changed.

## Why this exists alongside snapshot monitoring

Snapshot age answers *"does this dataset have a recent snapshot"*. It does not answer:

- **did the job succeed** — a run that aborted halfway leaves the datasets it already
  handled looking perfectly fresh,
- **was the job skipped** — `flock -n` returns immediately when the previous run is
  still going, and a skipped backup produces no snapshot and no error,
- **is the timer still firing** — a disabled or failed timer changes nothing that
  snapshot age can see until a full day has passed,
- **did the offsite copy arrive** — the offsite host is not in the inventory and is
  only reachable while the backup's WireGuard tunnel is up, so nothing can poll it.

## How it runs

The two backup scripts source `/root/zfs-backup-common.sh`, which runs each job under
its **own** lock and writes the outcome to `/var/lib/zfs-backup-status/<job>.status`:

```
job=backup-kubernetes
kind=local
target=backup/zfs-autobackup
start=1785596503
end=1785597103
duration=600
exit=0
result=success
```

`result` is one of **success**, **failed** or **locked**. `locked` comes from
`flock -n -E 99` and means the run never happened because the previous one was still
in progress — a skipped backup, counted as `success=0` everywhere.

Files are written to a temporary name and renamed into place, so the collector — which
polls every `monitoring_zfs_snapshot_interval` — never reads a half-written file.

Neither script uses `set -e`: one failing job must not skip the others, and the offsite
script's `EXIT` trap has to tear down the tunnel whatever happened. Failures are
tracked in `overall_rc` and returned at the end, so **the unit's exit status is now
meaningful** — which it was not before, since the old offsite script ended with
`systemctl stop wg-quick@wg0` and therefore always exited 0.

Both units are `Type=oneshot`, so a non-zero exit leaves them in `failed` state.

### The offsite mirror

The chain is `kubernetes` + `kubernetes-fast` (unencrypted) → `backup` (encrypted on
receive, key loaded) → offsite (**raw**, key never loaded). The offsite host holds the
same snapshots as `backup` and only those — it is a mirror, not an independent archive
with its own retention.

That is a correctness requirement, not a preference. zfs-autobackup sends an encrypted
source raw unless told to `--decrypt`, and on a raw stream ZFS accepts nothing after the
last common snapshot — `find_incompatible_snapshots()` in the upstream source is blunt
about it: *"in raw-mode nothing is compatible"*. So the moment the offsite side keeps a
snapshot that `backup` has thinned away, that snapshot becomes an incompatible one and
aborts the run. Two retention policies on one raw stream is a broken backup on a delay.

Three flags keep the sides identical, and each is load-bearing:

| flag | why |
|---|---|
| `--snapshot-format 'backup-kubernetes[-fast]-%Y%m%d%H%M%S'` | zfs-autobackup decides whether a snapshot is *its own* by parsing the name against this format — no property involved. Borrowing the local job's prefix is what lets the offsite job's thinner touch those snapshots at all; with its own prefix it owns nothing, thins nothing and `--destroy-missing` silently does nothing. |
| `--keep-source` / `--keep-target` | Both sides run the same schedule over the same snapshot list, so they reach the same decisions. |
| `--destroy-incompatible` | Resolves a divergence that slipped through by rolling the target back, instead of failing the job. |

`--other-snapshots` is deliberately **not** set: a snapshot the job does not own can never
be thinned on the offsite side, so it would sit there until it becomes the incompatible
one that breaks the next run.

One job per source tree, because `--snapshot-format` takes a single prefix and
`backup-kubernetes-fast-…` does not parse as `backup-kubernetes-%Y…`. That mismatch is
also what keeps each job's thinner off the other tree.

Each job therefore also gets its **own target root** — `…/zfs-autobackup/kubernetes-fast`
and `…/zfs-autobackup/kubernetes` — with `--strip-path 3` rather than a shared root with
`--strip-path 2`. The received paths are identical either way (the tree root strips to
nothing and lands on the target root itself), but `--destroy-missing` walks the *target
root*: on a shared root each job inspects the other job's datasets, owns none of their
snapshots, and logs `Destroy missing: has no snapshots made by us (please destroy
manually).` for every one of them. Scoping the root is what keeps that warning worth
reading.

Retention comes from **one** variable, `zfs_backup_keep_backup` in
[setup-storage.yml](../playbooks/nfs_servers/setup-storage.yml), used in all three places
that touch the backup tree: the local job's `--keep-target`, and the offsite job's
`--keep-source` *and* `--keep-target`. Splitting them apart re-creates the drift.

The offsite job holds its last common snapshot on `backup` under
`zfs_autobackup:offsite-backup-*`, which stops the local job from thinning the
incremental base away. The local job's attempt to destroy it fails harmlessly —
`ZfsDataset.destroy()` swallows it and the exit code counts failed *datasets*, so this
does not show up as a failed job.

> **First run after switching to mirroring:** the offsite side stops being an
> archive-everything target, so this run deletes every offsite snapshot the schedule no
> longer keeps, and `--destroy-missing 30d` removes datasets that are gone from `backup`.
> Dry-run it once before letting the timer do it:
>
> ```bash
> /root/.venv/bin/zfs-autobackup --test offsite-backup-kubernetes \
>   storage-1/storage-0-backup/zfs-autobackup/kubernetes \
>   -v --ssh-target=root@<offsite-host> --strip-path 3 --no-snapshot \
>   --snapshot-format 'backup-kubernetes-%Y%m%d%H%M%S' --destroy-incompatible
> ```
>
> The tunnel has to be up for that (`systemctl start wg-quick@wg0.service`).

#### When a dataset gets stranded offsite

`--destroy-incompatible` resolves a divergence by destroying the target's snapshots. If it
destroys *all* of them — which is what happens when the source dataset was recreated and
shares no history at all — the offsite dataset survives with its data but **zero
snapshots**. zfs-autobackup then treats it as new and sends a full stream, and the receive
fails for good:

```
-> …/kubernetes-fast/nextcloud/database (new)
! [Target] STDERR > cannot receive new filesystem stream: zfs receive -F cannot be used to
  destroy an encrypted filesystem or overwrite an unencrypted one with an encrypted one
```

`-F` may not overwrite an existing encrypted dataset, and the stream is raw, so the job
cannot dig itself out. It repeats every night until someone destroys the target by hand:

```bash
ssh root@<offsite-host> zfs destroy -r <stranded-dataset>
```

That is safe precisely *because* the dataset has no snapshots — it is not a restorable
backup of anything, only leftover bytes. The next run re-sends it in full.

Find them in the capture rather than the log — `snapshot_count` of 0 is the signature:

```bash
awk -F'\t' '$2 == 0' /var/lib/zfs-backup-status/offsite-remote.tsv
```

Note that these rows are invisible to the *offsite copy is stale* alert: with no
snapshots there is no `latest_creation`, so the collector emits no `latest_age_seconds`
for them. `snapshot_count` is the only field that catches this.

### Offsite preflight

Once the tunnel is up and before either offsite job runs, the script checks the far
side in two steps, so a failure says which one broke:

1. **WireGuard handshake** with the peer in the last 180s. If there isn't one, the remote
   router isn't answering. Each failed check re-resolves the `Endpoint` hostname
   (`wg set … endpoint`), because wg-quick resolved it only once, at startup.
2. **`ssh root@<offsite-host> true`** with `ConnectTimeout=15`. If the handshake is
   there but this fails, the router is up and the host behind it isn't.

It checks `zfs_backup_offsite_preflight_attempts` times (default 10),
`zfs_backup_offsite_preflight_interval` seconds apart (default 60). Each attempt logs
`offsite preflight N/10: no-handshake|ssh-unreachable (endpoint <ip:port>)`. When the
preflight gives up, the run is skipped: both offsite jobs get `result=failed` with
`exit=98` (`OFFSITE_UNREACHABLE_RC`), and `offsite-probe.status` gets `result=failed`
plus `reason=no-handshake` or `reason=ssh-unreachable`. The unit fails within about
10 minutes instead of sitting through two 2-minute SSH connect timeouts inside
zfs-autobackup.

Before this, a whole run of these failures (2026-11-09 to 2026-11-20) showed up only as
`returned exit code 255` and couldn't be traced to either side.

```bash
journalctl -u zfs-offsite-autobackup.service | grep -E 'preflight|reachable'
```

### Offsite capture

At the end of the offsite run, while the tunnel is still up, the script reads the
remote target over SSH and writes one row per dataset to
`/var/lib/zfs-backup-status/offsite-remote.tsv`:

```
# captured=1785592903 host=<offsite-host> target=storage-1/storage-0-backup/zfs-autobackup
<dataset>	<snapshot_count>	<latest_creation>	<latest_snapshot>
```

Datasets with no snapshot at all are included with count 0, so an offsite dataset that
was created but never received data is visible rather than absent.

A failed probe does **not** overwrite the file — the last good picture stays and simply
ages, which is what `capture_age_seconds` measures. The probe's own outcome goes to
`offsite-probe.status` either way, so "the probe failed today" and "the offsite run
never started" stay distinguishable.

```bash
systemctl status zfs-autobackup.service zfs-offsite-autobackup.service
systemctl list-timers 'zfs-*autobackup*'
/usr/local/bin/zfs-backup-job-metrics          # what it emits
cat /var/lib/zfs-backup-status/*.status
```

## Measurements

All series carry the `host` tag (the Ansible `inventory_hostname`) — for the offsite
series that is the NFS server that captured them, while the offsite host itself is the
`host` **tag** on `zfs_backup_remote`.

### `zfs_backup_job`

One series per backup job, from the status files.

| | |
|---|---|
| tags | `job`, `kind` (`local`/`offsite`), `target` |
| fields | `result`, `success`, `exit_code`, `duration_seconds`, `last_start`, `last_end`, `age_seconds` |

### `zfs_backup_unit`

One series per unit, from `systemctl show`. Services report `result`/`exit_code`;
timers report when they last fired and when they fire next.

| | |
|---|---|
| tags | `unit`, `unit_type` (`service`/`timer`) |
| fields | `active_state`, `sub_state`, `result`, `success`, `exit_code`, `last_start`, `last_finish`, `age_seconds`, `next_elapse`, `seconds_until_next`, `restarts` |

### `zfs_backup_remote`

One series per dataset on the offsite host, as of the last successful capture.

| | |
|---|---|
| tags | `host` (the offsite host), `dataset` |
| fields | `snapshot_count`, `latest_creation`, `latest_age_seconds`, `latest_snapshot`, `capture_age_seconds` |

`latest_age_seconds` is the age of the remote snapshot **now**, not at capture time —
so it keeps growing between nightly runs exactly like the local ages do.

### `zfs_backup_remote_probe`

| | |
|---|---|
| tags | `host`, `target` |
| fields | `ok`, `last_probe`, `probe_age_seconds`, `capture_age_seconds`, `datasets` |

### `zfs_backup_job_collector`

Emitted on every run — a run with no `zfs_backup_job` series means an empty or
unreadable status directory, not healthy backups.

| | |
|---|---|
| fields | `jobs`, `units`, `remote_datasets`, `duration_ms` |

## Grafana panels

Same fixed-lookback rule as the snapshot dashboard: the collector writes every
5 minutes, so use `range(start: -48h)` rather than `v.timeRangeStart`. 48 h here, not
24 h — the offsite job runs once a day and a panel must still show yesterday's result
after a missed run.

### Job outcome (Table panel)

The main panel: one row per job, its last result, when it finished and how long it took.

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_job")
  |> filter(fn: (r) =>
      r._field == "result" or
      r._field == "success" or
      r._field == "last_end" or
      r._field == "age_seconds" or
      r._field == "duration_seconds")
  |> group(columns: ["job", "_field"])
  |> last()
  |> keep(columns: ["job", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["job"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => ({
      job:      r.job,
      result:   r.result,
      finished: time(v: r.last_end * 1000000000),
      age:      r.age_seconds,
      duration: r.duration_seconds,
      ok:       r.success,
  }))
  |> sort(columns: ["ok", "age"], desc: true)
```

The regroup-before-`last()` trick is the same one the snapshot dashboard needs, and for
the same reason — see
[zfs-snapshot-monitoring.md](zfs-snapshot-monitoring.md#backup-state-per-dataset-table-panel).

Panel setup: `age` and `duration` → unit **seconds (s)**; `finished` → unit
**Datetime**; `result` → value mappings `success` green, `locked` yellow,
`failed` red.

### Backup health (Stat panel)

One number for the dashboard header — how many jobs did not succeed on their last run.

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_job" and r._field == "success")
  |> group(columns: ["job"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value == 0)
  |> count()
```

Thresholds green `0` / red `1`. An empty result renders as "No data" — set **Stat →
Standard options → No value** to `0` so a healthy state does not look broken.

### Offsite freshness (Table panel)

What actually sits on the offsite host, and how stale the picture is.

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_remote")
  |> filter(fn: (r) =>
      r._field == "latest_age_seconds" or
      r._field == "snapshot_count" or
      r._field == "capture_age_seconds")
  |> group(columns: ["dataset", "_field"])
  |> last()
  |> keep(columns: ["dataset", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["dataset"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => ({
      dataset:      r.dataset,
      snapshots:    r.snapshot_count,
      newest_age:   if exists r.latest_age_seconds then r.latest_age_seconds else 0,
      captured_ago: r.capture_age_seconds,
  }))
  |> sort(columns: ["newest_age"], desc: true)
```

Units **seconds (s)**. As on the snapshot dashboard, map `newest_age` value `0` to the
text `never` — a dataset that exists offsite but never received a snapshot has no age.

### Time until the next run (Stat panel)

Catches a timer that was disabled, which no age-based alert notices for a full day.

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_unit" and r._field == "seconds_until_next")
  |> group(columns: ["unit"])
  |> last()
```

## Alert conditions

Only the first rule below is provisioned. The rest are queries to build by hand
— or to add to the same provisioning file, which is the cheaper option now that
the file exists.

### Provisioning

Grafana reads `/etc/grafana/provisioning`, which the pod mounts from the
`grafana-provisioning` dataset. The mount **replaces** the image's own
provisioning tree, so `monitoring.yml` creates every subdirectory Grafana looks
for and renders the rules into `alerting/`:

| | |
|---|---|
| template | [playbooks/monitoring/templates/grafana/alerting/zfs-backup-alerts.yaml.j2](../playbooks/monitoring/templates/grafana/alerting/zfs-backup-alerts.yaml.j2) |
| lands at | `<grafana-provisioning mount>/alerting/zfs-backup-alerts.yaml` |
| settings | `monitoring_grafana_alert_*`, `monitoring_grafana_smtp_*` in [group_vars/monitoring/env.yml](../inventories/production/group_vars/monitoring/env.yml) |

Run `monitoring` → `monitoring.yml` from the **Playbook Runner** dashboard.

Provisioned rules and contact points are **read-only in the UI** — change the
template and re-run, editing in the browser is refused.

Two things the rules depend on that are not derivable from the repo:

- `monitoring_grafana_influxdb_datasource_uid` — the InfluxDB data source was
  created in the UI, so its UID is whatever Grafana generated
  (`select name, uid from data_source;` in `grafana.db`). A rule pointing at a
  UID that does not exist fails evaluation rather than reporting healthy —
  `execErrState: Alerting` in the template makes that visible instead of silent.
- SMTP. `monitoring_grafana_smtp_host` empty means Grafana runs without mail:
  the rule still evaluates and shows up under **Alerting → Alert rules**, it
  just delivers nothing. Setting the host adds `GF_SMTP_USER`/`GF_SMTP_PASSWORD`
  to the pod, which must exist as `grafana_smtp_user` / `grafana_smtp_password`
  in `monitoring_podman_secrets` (`ansible-vault edit
  inventories/production/group_vars/monitoring/vault.yml`) — a missing key stops
  the pod from starting.

### A job's last run did not succeed

Covers `failed` and `locked` alike. **Provisioned** as
`zfs-backup-job-not-succeeded`.

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_job" and r._field == "success")
  |> group(columns: ["job"])
  |> last()
  |> keep(columns: ["_time", "_value", "job"])
```

The provisioned form keeps one series per job instead of collapsing them with
`|> group() |> filter(fn: (r) => r._value == 0)`, so Grafana raises one alert
instance per job and `{{ $labels.job }}` carries the job name into the mail.
`success < 1` is the condition, evaluated every
`monitoring_grafana_alert_interval` and firing after
`monitoring_grafana_alert_pending_period`.

`noDataState: Alerting` is deliberate: a job that stops reporting altogether —
dead collector, dead Telegraf, dead host — is the same outage as a failing one,
and the `success == 1` series would simply stop rather than turn 0.

### A job stopped completing

`success == 1` stays true forever if the job simply never runs again, so the age of the
last completion needs its own rule. Both timers fire daily (01:00 local, 18:00 offsite),
so 26 h allows one missed run's worth of slack:

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_job" and r._field == "age_seconds")
  |> group(columns: ["job"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value > 93600)
```

### A unit or timer is in a bad state

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_unit" and r._field == "success")
  |> group(columns: ["unit"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value == 0)
```

### The offsite copy is stale

The one that matters most, because it is the only rule that looks at data outside the
house. 50 h — the offsite job runs once daily and this must not fire on a single miss:

```flux
from(bucket: "monitoring")
  |> range(start: -48h)
  |> filter(fn: (r) => r._measurement == "zfs_backup_remote" and r._field == "latest_age_seconds")
  |> group(columns: ["dataset"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value > 180000)
```

Pair it with a rule on `zfs_backup_remote_probe.capture_age_seconds` above the same
threshold: if the probe has not run, every `zfs_backup_remote` age is a stale
measurement rather than a fresh reading, and the rule above would be reporting on data
nobody verified.

## Tuning

`monitoring_zfs_backup_status_dir` is read by **both** playbooks — the backup scripts
write it and the collector reads it, so change it in `group_vars/monitoring/env.yml`
only and re-run both playbooks.

`monitoring_zfs_backup_units` selects which units are reported. Add a unit here and it
appears in `zfs_backup_unit` with no other change.
