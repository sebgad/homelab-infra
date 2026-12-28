# Server and Container Load

CPU, memory and disk use of the servers, and CPU time per container, shipped to the
monitoring InfluxDB and shown on the **Overview** and **Services** dashboards in the monitoring Grafana.

| What | Collected by | Roll out with |
| --- | --- | --- |
| Servers | `telegraf-host-metrics.service`, one per server | [setup-host-metrics.yml](../playbooks/monitoring/setup-host-metrics.yml) |
| Containers | [podman-container-health-metrics.py](../playbooks/monitoring/files/podman-container-health-metrics.py), run by the per-user agents | [setup-telegraf.yml](../playbooks/monitoring/setup-telegraf.yml) |

## Servers

The hosts are the members of the `monitoring` inventory group, which also supplies the
InfluxDB address and token. Telegraf has to be installed already; the playbook stops
with a hint if it is not.

| Measurement | Fields |
| --- | --- |
| `cpu` | `usage_idle`, `usage_iowait`, `usage_steal`, over all cores |
| `mem` | `total`, `available` |
| `swap` | `total`, `used` |
| `system` | `load1`, `load5`, `load15`, `n_cpus`, `uptime` |
| `disk` | `total`, `used`, `free`, `used_percent`, `inodes_used_percent`, per `path` |
| `zfs` | `arcstats_size`, NFS servers only |
| `x509_cert` | `expiry`, seconds left per `source` |

**Memory on the NFS server:** the kernel counts the ZFS cache as used, although it is
given back on demand. Memory in use is `total - available - arcstats_size`.

**Disks** are an explicit list, `/` and `/boot`. Set `monitoring_host_metrics_mount_points`
to change it. Do not add NFS mounts: a hanging one would block the agent. The storage
pools are covered by `zfs_dataset_snapshots`.

**Certificates:** identity-server connects to every address in
`monitoring_certificate_sources` each 15 minutes. podman-server and nfs-server read the
one of their own Cockpit (`monitoring_certificate_local_sources`), because its port is
only open to the admin hosts. The alert **Certificate expiring** mails
when one has fewer than `monitoring_certificate_days` left, or could not be read for
`monitoring_certificate_silent_hours`.

## CPU per container

`podman_container_cpu` has one field, `usage_seconds`: the CPU time used since the
container started, read from its cgroup. It is a counter, so the load is its rise per
second, where 1.0 is one core:

```flux
from(bucket: "monitoring")
  |> range(start: -1h)
  |> filter(fn: (r) => r._measurement == "podman_container_cpu")
  |> derivative(unit: 1s, nonNegative: true)
```

**Do not use the `CPU` field in `podman_container_stats`.** With `--no-stream` podman
divides by the container's whole lifetime, so the value is the average since the start:
it spikes at a restart and then fades, whatever the container is doing.

## Checking it

```bash
systemctl status telegraf-host-metrics
journalctl -u telegraf-host-metrics -f
```
