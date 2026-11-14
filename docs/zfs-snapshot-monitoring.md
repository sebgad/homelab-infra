# ZFS Snapshot Monitoring

Snapshot state of every ZFS dataset on the NFS servers, shipped to the monitoring
InfluxDB by a dedicated Telegraf instance.

This is the *result* half of backup observation — which datasets have recent snapshots.
Whether the jobs that should produce them actually succeeded, and whether the offsite
copy arrived, is [ZFS Backup Job Monitoring](zfs-backup-job-monitoring.md).

- Playbook: [playbooks/monitoring/setup-zfs-snapshot-monitoring.yml](../playbooks/monitoring/setup-zfs-snapshot-monitoring.yml)
- Collector: [playbooks/monitoring/files/zfs-snapshot-metrics.py](../playbooks/monitoring/files/zfs-snapshot-metrics.py)
- Settings: `monitoring_zfs_snapshot_*` in
  [inventories/production/group_vars/monitoring/env.yml](../inventories/production/group_vars/monitoring/env.yml)

Run `monitoring` → `setup-zfs-snapshot-monitoring.yml` from the **Playbook Runner** dashboard
(▶ on the playbook card).

## How it runs

`telegraf-zfs-snapshots.service` on each `nfs_servers` host calls
`/usr/local/bin/zfs-snapshot-metrics` every `monitoring_zfs_snapshot_interval`
(default 5 min) and writes InfluxDB line protocol to the `monitoring` bucket.

The agent runs as the unprivileged `telegraf` user; reading ZFS state needs root, so
`/etc/sudoers.d/telegraf-zfs-snapshot-metrics` permits that one root-owned script and
nothing else. The distribution's own `telegraf.service` is stopped and disabled on
these hosts — only the explicitly configured instance runs, so no unrequested host
metrics end up in the bucket.

```bash
systemctl status telegraf-zfs-snapshots
journalctl -u telegraf-zfs-snapshots -f
runuser -u telegraf -- sudo -n /usr/local/bin/zfs-snapshot-metrics   # what it emits
```

## Measurements

All series carry the `host` tag (the Ansible `inventory_hostname`).

### `zfs_dataset_snapshots`

One series per filesystem/volume — **including datasets with no snapshot at all**, which
is what makes "this dataset stopped being snapshotted" alertable.

| | |
|---|---|
| tags | `pool`, `dataset`, `dataset_type` |
| fields | `snapshot_count`, `latest_creation`, `latest_age_seconds`, `latest_snapshot`, `oldest_creation`, `oldest_age_seconds`, `snapshot_used_bytes`, `written_since_latest_snapshot_bytes`, `used_bytes`, `referenced_bytes`, `available_bytes` |

Datasets without snapshots report `snapshot_count=0` and carry no age fields.

### `zfs_snapshot_group`

One series per (dataset, snapshot prefix). zfs-autobackup names snapshots
`<backup-name>-<YYYYMMDDHHMMSS>`, so the prefix is the job that created them —
`backup-kubernetes`, `backup-kubernetes-fast`.

**The offsite jobs have no prefix of their own.** They run with `--no-snapshot` and a
`--snapshot-format` borrowed from the local job, so they create nothing and mirror the
existing `backup-kubernetes-*` snapshots; there is no `offsite-backup-*` snapshot
anywhere (see [the mirror contract](zfs-backup-job-monitoring.md#the-offsite-mirror)).
Offsite progress is
therefore invisible in this measurement — it is covered by `zfs_backup_remote` in
[ZFS Backup Job Monitoring](zfs-backup-job-monitoring.md). Confirm with
`zfs list -t snapshot -o name -r backup/zfs-autobackup | sed 's/.*@//' | sort -u`.

| | |
|---|---|
| tags | `pool`, `dataset`, `prefix` |
| fields | `snapshot_count`, `latest_creation`, `latest_age_seconds`, `latest_snapshot`, `snapshot_used_bytes` |

### `zfs_snapshot_collector`

Emitted on every run even when nothing else is — a run with no dataset series means a
broken filter, not a healthy host.

| | |
|---|---|
| fields | `datasets`, `snapshots`, `duration_ms` |

## Grafana panels

Flux queries against the `monitoring` bucket (the InfluxDB data source Grafana already
uses).

All of these use a **fixed lookback** (`range(start: -24h)`) instead of Grafana's
`v.timeRangeStart`. The collector writes every 5 minutes, so a dashboard zoomed to
"last 5 minutes" would otherwise show an empty panel.

### Backup state per dataset (Table panel)

The main panel: one row per dataset, when its newest snapshot was taken, how old that
is, and how many snapshots exist.

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots")
  |> filter(fn: (r) =>
      r._field == "latest_creation" or
      r._field == "latest_age_seconds" or
      r._field == "snapshot_count")
  |> group(columns: ["dataset", "_field"])
  |> last()
  |> keep(columns: ["dataset", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["dataset"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => ({
      dataset:       r.dataset,
      last_snapshot: if exists r.latest_creation then time(v: r.latest_creation * 1000000000) else time(v: 0),
      age:           if exists r.latest_age_seconds then r.latest_age_seconds else 0,
      snapshots:     r.snapshot_count,
  }))
  |> sort(columns: ["age"], desc: true)
```

**One row per dataset.** `last()` alone returns the newest point *per series*, and a
series is identified by its whole tag set — so a dataset that has ever been written with
a different `host`, `pool` or `dataset_type` tag (agent renamed, filesystem turned into
a volume, an old collector still writing) yields one row per tag combination, and the
same dataset appears several times. Regrouping on `dataset, _field` **before** `last()`
collapses those into a single series first, so exactly the newest point survives, and
`rowKey: ["dataset"]` then guarantees one row out of `pivot`.

The `host` column is deliberately gone: keeping it would reinstate the duplicates it is
there to prevent. With a second NFS server exporting identically named pools, group and
pivot on `["host", "dataset"]` instead and accept a row per host.

Panel setup: `age` → unit **seconds (s)**, thresholds green / yellow `93600` (26 h) /
red `172800` (48 h); `last_snapshot` → unit **Datetime**. Stalest dataset sorts to the
top.

A dataset that was never snapshotted has no age at all and comes through as `age = 0`,
which would render as a green "0 s" — the opposite of the truth. Add a **value mapping**
on `age`: value `0` → display text `never`, colour grey. Real ages are always minutes or
more (the collector runs every 5 min), so an exact 0 unambiguously means "no snapshot".

### Tree view (dataset hierarchy)

ZFS dataset names are already a path (`kubernetes-fast/monitoring/influxdb/data`) and
every parent is itself a dataset, so the hierarchy can be drawn by indenting each row
under its parent. Same data as above, one extra `map` — the `tree` column replaces
`dataset`:

```flux
import "strings"

from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots")
  |> filter(fn: (r) =>
      r._field == "latest_creation" or
      r._field == "latest_age_seconds" or
      r._field == "snapshot_count")
  |> group(columns: ["dataset", "_field"])
  |> last()
  |> keep(columns: ["dataset", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["dataset"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => {
      parts = strings.split(v: r.dataset, t: "/")
      depth = length(arr: parts) - 1

      return {
        // "/" → " " so children sort directly under their parent: "kubernetes/x"
        // has to come before "kubernetes-fast", and " " sorts before "-".
        sortkey:       strings.replaceAll(v: r.dataset, t: "/", u: " "),
        tree:          (if depth == 0 then "" else strings.repeat(v: "│  ", i: depth - 1) + "└─ ") + parts[depth],
        last_snapshot: if exists r.latest_creation then time(v: r.latest_creation * 1000000000) else time(v: 0),
        age:           if exists r.latest_age_seconds then r.latest_age_seconds else 0,
        snapshots:     r.snapshot_count,
      }
  })
  |> sort(columns: ["sortkey"])
  |> drop(columns: ["sortkey"])
```

```
kubernetes                        2026-07-31 01:00   3.2 hour    14
└─ monitoring                     2026-07-31 01:00   3.2 hour    14
│  └─ influxdb                    never              never        0
│  │  └─ data                     2026-07-31 01:00   3.2 hour    14
kubernetes-fast                   2026-07-31 01:30   2.7 hour    31
```

The row order carries the hierarchy, so **do not** sort this panel by age — clicking a
column header in Grafana breaks the tree. Use the flat table above when you want
stalest-first, this one when you want structure.

Box-drawing characters are used instead of leading spaces because the table cell renders
as HTML and would collapse them. Grafana's table font is proportional, so deep branches
line up approximately rather than exactly.

### Tree view with collapsible rows

The core Table panel has no tree renderer — the query above only *looks* like a tree
because the label text is indented. For real expand/collapse the hierarchy has to arrive
as **separate columns**, one per level, because that is what both options below group on.

#### Pool → dataset, core Grafana only

Grafana's **Group to nested tables** transformation gives genuinely foldable rows without
installing anything. Grouping by several fields produces one composite parent level, not
one level per field, so this is a two-level tree: pool on top, its datasets nested
underneath.

Query — the flat one with `pool` kept as a column:

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots")
  |> filter(fn: (r) =>
      r._field == "latest_creation" or
      r._field == "latest_age_seconds" or
      r._field == "snapshot_count")
  |> group(columns: ["pool", "dataset", "_field"])
  |> last()
  |> keep(columns: ["pool", "dataset", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["pool", "dataset"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => ({
      pool:          r.pool,
      dataset:       r.dataset,
      last_snapshot: if exists r.latest_creation then time(v: r.latest_creation * 1000000000) else time(v: 0),
      age:           if exists r.latest_age_seconds then r.latest_age_seconds else 0,
      snapshots:     r.snapshot_count,
  }))
  |> sort(columns: ["pool", "dataset"])
```

Panel → Transformations → **Group to nested table**:

| Field | Setting |
|---|---|
| `pool` | Group by |
| `age` | Calculation **Max** — the parent row shows its worst child |
| `snapshots` | Calculation **Total** |
| `dataset`, `last_snapshot` | leave without a calculation; they appear in the nested rows |

#### Full path, Business Table plugin

For the whole `pool/service/component/data` path as one collapsible tree, the
[Business Table](https://grafana.com/grafana/plugins/volkovlabs-table-panel/) panel
(`volkovlabs-table-panel`) has a tree view that nests one level per grouped column. The
Grafana container installs it through `GF_INSTALL_PLUGINS` in
[playbooks/monitoring/templates/k8s/deployment.yml.j2](../playbooks/monitoring/templates/k8s/deployment.yml.j2)
— it lands in the persisted `/var/lib/grafana` volume, so it is downloaded once rather
than on every container start. Roll it out with:

Run `monitoring` → `monitoring.yml` from the **Playbook Runner** dashboard.

Query — one column per path level. Six levels because zfs-autobackup replicates the
source tree underneath its target, so `backup/zfs-autobackup/kubernetes/…` datasets are
deeper than the ones they came from:

```flux
import "strings"

from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots")
  |> filter(fn: (r) =>
      r._field == "latest_creation" or
      r._field == "latest_age_seconds" or
      r._field == "snapshot_count")
  |> group(columns: ["dataset", "_field"])
  |> last()
  |> keep(columns: ["dataset", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["dataset"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => {
      parts = strings.split(v: r.dataset, t: "/")
      n     = length(arr: parts)

      return {
        level1:        parts[0],
        level2:        if n > 1 then parts[1] else "",
        level3:        if n > 2 then parts[2] else "",
        level4:        if n > 3 then parts[3] else "",
        level5:        if n > 4 then parts[4] else "",
        level6:        if n > 5 then parts[5] else "",
        last_snapshot: if exists r.latest_creation then time(v: r.latest_creation * 1000000000) else time(v: 0),
        age:           if exists r.latest_age_seconds then r.latest_age_seconds else 0,
        snapshots:     r.snapshot_count,
      }
  })
  |> sort(columns: ["level1", "level2", "level3", "level4", "level5", "level6"])
```

In the panel's column editor, enable grouping on `level1`…`level4` in order (the levels
beyond the actual depth carry empty strings and can stay ungrouped). Group the levels
you care about — every grouped level adds a fold.

### Backup state per job (Table panel)

Same thing per snapshot-creating job, so `backup-kubernetes` and `backup-kubernetes-fast`
are separate rows for a dataset that both cover. As above, the offsite jobs do not appear
here — use the offsite freshness panel in
[ZFS Backup Job Monitoring](zfs-backup-job-monitoring.md#offsite-freshness-table-panel)
for those.

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_snapshot_group")
  |> filter(fn: (r) => r._field == "latest_creation" or r._field == "latest_age_seconds")
  |> group(columns: ["dataset", "prefix", "_field"])
  |> last()
  |> keep(columns: ["dataset", "prefix", "_field", "_value"])
  |> group()
  |> pivot(rowKey: ["dataset", "prefix"], columnKey: ["_field"], valueColumn: "_value")
  |> map(fn: (r) => ({
      dataset:       r.dataset,
      job:           r.prefix,
      last_snapshot: time(v: r.latest_creation * 1000000000),
      age:           r.latest_age_seconds,
  }))
  |> sort(columns: ["age"], desc: true)
```

Add `|> filter(fn: (r) => r.prefix =~ /^backup-kubernetes-fast/)` after the measurement
filter to narrow it to one job.

### Oldest snapshot age (Stat panel)

Single number for the dashboard header — the age of the most neglected dataset.

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots" and r._field == "latest_age_seconds")
  |> group(columns: ["dataset"])
  |> last()
  |> group()
  |> max()
```

Unit **seconds (s)**, same thresholds as above.

### Snapshot age over time (Time series panel)

Sawtooth: rises through the day, drops to zero on every successful run. A step that
keeps climbing is a backup that stopped.

```flux
from(bucket: "monitoring")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots" and r._field == "latest_age_seconds")
  |> group(columns: ["dataset"])
  |> aggregateWindow(every: v.windowPeriod, fn: last, createEmpty: false)
  |> keep(columns: ["_time", "_value", "dataset"])
```

Legend `{{dataset}}`, unit **seconds (s)**.

### Alert condition

Datasets whose newest snapshot is older than 26 h — both zfs-autobackup timers fire
daily (01:00 local, 18:00 offsite), so 26 h allows one missed run's worth of slack:

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots" and r._field == "latest_age_seconds")
  |> group(columns: ["dataset"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value > 93600)
```

Datasets that have never been snapshotted at all (no age field to alert on, so they
need their own rule):

```flux
from(bucket: "monitoring")
  |> range(start: -24h)
  |> filter(fn: (r) => r._measurement == "zfs_dataset_snapshots" and r._field == "snapshot_count")
  |> group(columns: ["dataset"])
  |> last()
  |> group()
  |> filter(fn: (r) => r._value == 0)
```

## Tuning

Scratch or replication-target datasets that should not raise alerts can be filtered out
in `group_vars/monitoring/env.yml` (Python regexes, matched against the full dataset
name):

```yaml
monitoring_zfs_snapshot_exclude_patterns:
  - "^backup/zfs-autobackup"
```
