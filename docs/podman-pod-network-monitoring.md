# Podman Pod Network Monitoring

Network IO per service — throughput in bits/s, plus bytes, packets, errors and drops in
and out of each rootless Podman pod on the podman servers, shipped to the monitoring
InfluxDB by the per-user Telegraf agents.

- Collector: [playbooks/monitoring/files/podman-pod-network-metrics.py](../playbooks/monitoring/files/podman-pod-network-metrics.py)
- Playbook: [playbooks/monitoring/setup-telegraf.yml](../playbooks/monitoring/setup-telegraf.yml)
- Agent config: [roles/podman/telegraf/templates/telegraf.conf.j2](../roles/podman/telegraf/templates/telegraf.conf.j2)
- Settings: `telegraf_pod_network_*` in
  [roles/podman/telegraf/defaults/main.yml](../roles/podman/telegraf/defaults/main.yml)

Run `monitoring` → `setup-telegraf.yml` from the **Playbook Runner** dashboard
(▶ on the playbook card).

## Why a separate collector

One service = one OS user = one pod, and every container in a pod shares the infra
container's network namespace. `podman pod stats` therefore reports the *same* NET IO
on every container row of a pod:

```
$ podman pod stats --no-stream --format json
  { "Name": "ollama-ollama",  "NetIO": "49.84kB / 16.55kB", ... }
  { "Name": "ollama-web-ui",  "NetIO": "49.84kB / 16.55kB", ... }
```

Those values still land in `podman_container_stats` as `NetIO_rx_MB` / `NetIO_tx_MB`,
but **summing them over a pod multiplies the traffic by the number of containers**.
They are also pre-rounded to four significant digits by podman's own formatting.

This collector reads the counters once per pod instead, directly out of the namespace
at `/proc/<infra container pid>/net/dev` — exact byte counters, one series per pod.
It needs no privileges: the infra container process belongs to the same rootless
Podman user the agent runs as.

## How it runs

The per-user `telegraf.service` — one instance inside each podman user's
`systemd --user` — calls `/usr/local/bin/podman-pod-network-metrics` every
`telegraf_interval` (default 60 s) and writes line protocol to the `monitoring` bucket.
New service users get the agent through `podman/deploy-app`; existing ones are rolled
out from `podman_monitor_users` by `setup-telegraf.yml`.

```bash
# as the service user, e.g. immich. --state-file keeps the hand run out of the
# agent's cache; run it twice, the rate fields only appear on the second run.
sudo -u immich XDG_RUNTIME_DIR=/run/user/$(id -u immich) \
  /usr/local/bin/podman-pod-network-metrics --state-file /tmp/netcheck.json
sudo -u immich XDG_RUNTIME_DIR=/run/user/$(id -u immich) \
  systemctl --user status telegraf
```

## Measurements

All series carry `host` (the Ansible `inventory_hostname`) and `podman_user`, the
service user the agent runs as — that tag is the service identity across every
measurement the agent writes.

### `podman_pod_network`

One series per (pod, interface). Loopback is left out: it only carries traffic between
containers of the same pod, never in or out of the service.

| | |
|---|---|
| tags | `pod`, `pod_id`, `interface` |
| rate fields | `rx_bits_per_second`, `tx_bits_per_second`, `interval_seconds` |
| counter fields | `rx_bytes`, `rx_packets`, `rx_errors`, `rx_dropped`, `tx_bytes`, `tx_packets`, `tx_errors`, `tx_dropped` |

**The `*_bits_per_second` fields are the throughput since the previous run** — plot them
directly, no derivative needed. `interval_seconds` is the window they were averaged
over, i.e. how far apart the two samples actually were.

**Everything else is a counter** since the network namespace was created. They stay for
totals over a window (`increase()`) and as the raw material the rate comes from, and
they drop back to zero when the pod restarts — never take a plain difference of two
samples.

The rate needs a previous sample, so it is **absent** — not zero — on the first run
after the agent starts, after the pod restarted (the counter went backwards), and when
the gap to the previous sample exceeds `--max-gap`. A gap in the data is not the same
claim as "no traffic". Grafana draws those as breaks in the line unless *Connect null
values* is on.

### `podman_pod_network_collector`

Always emitted, even when no pod could be read — an agent that silently stops reporting
pods looks exactly like a host with no pods otherwise.

| | |
|---|---|
| fields | `pods`, `pods_reported`, `interfaces`, `rates`, `duration_ms` |

A pod that is not running has no namespace to read: it counts in `pods` but not in
`pods_reported`. `rates` is how many of the `interfaces` series carried a
`*_bits_per_second` this run — persistently below `interfaces` means pods are crash
looping or the state cache cannot be written.

## Where the rate comes from

A bits/s value needs two samples, so the collector caches the previous counters and a
`CLOCK_MONOTONIC` timestamp in `$XDG_RUNTIME_DIR/podman-pod-network-metrics.json` —
per user, on tmpfs, wiped on reboot along with the container counters it describes.
`telegraf.service` pins `XDG_RUNTIME_DIR` to `/run/user/%U`, which is also what lets
`podman` find the rootless socket, so nothing extra has to be configured per user.

The monotonic clock means an NTP step cannot turn into a bogus rate, and a cache that
outlived a reboot is recognised as stale rather than differenced against fresh
counters. A missing or corrupt cache costs exactly one interval of rates; the counters
are emitted regardless.

Doing this in the collector rather than in Grafana matters once retention downsampling
is in play: a rate computed at collection time is correct at any resolution, while a
derivative taken after the fact can only work with whatever the downsampler kept.

## Grafana panels

### Throughput per service (Time series panel)

Bits per second, one series per service. No derivative — the field already is the rate.
One query per direction, so each can be named and styled on its own:

```flux
// Query A - ingress. Query B is the same with tx_bits_per_second.
from(bucket: "monitoring")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement == "podman_pod_network")
  |> filter(fn: (r) => r._field == "rx_bits_per_second")
  |> group(columns: ["pod"])          // one series per service, see below
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
```

`group(columns: ["pod"])` **replaces** the group key rather than subtracting from it:
whatever else the series carry — `pod_id`, `interface`, `host`, `podman_user` —
collapses into one table per pod. That is the restart problem solved in one line, and
it keeps working when another tag is added later.

`fn: mean` is correct here only because the field is already a rate — averaging two
*counter* readings is meaningless. `createEmpty: false` leaves windows without a sample
empty rather than zero.

Panel options:

- **Unit** → *Data rate → bits/sec(SI)*.
- **Display name** → `${__field.labels.pod}`, otherwise the legend prints the field
  name and the whole group key. With two queries, set it per query through the *Fields
  returned by query* override matcher: `${__field.labels.pod} in` / `… out`.
- **Connect null values** → off. The rate is absent by design at a pod restart; a break
  in the line is the honest rendering.
- Egress below the axis: override on Query B → *Graph styles → Transform → Negative Y*.
- **Legend → Values → Max, Mean.** Directly meaningful on a rate field; they would be
  nonsense on the counter fields.

#### Grouping across pod restarts

`pod_id` is the network namespace's identity, so recreating a pod — any
`systemctl --user restart`, which re-runs `podman kube play` — starts a **new series**.
Without the regrouping above, the panel draws one service as two lines.

The tag is collected anyway because it is what keeps the counter fields correct: two
namespaces genuinely are two counters, and merging them before `increase()` would
invent traffic. Collapse it at query time instead. `pod` and `podman_user` are both
stable across restarts — one service is one user is one pod — so either works as the
grouping column.

Note that grouping does not fill the restart itself. The collector keys its rate cache
by `pod_id`, so the first sample of the new pod has nothing to difference against and
carries counters but no rate: one missing point, rather than a spike invented from a
counter that restarted at zero.

#### More than one interface per pod

Collapsing `interface` into the pod's table puts two rows on the same timestamp, and
`aggregateWindow(fn: mean)` then averages them — showing roughly half the pod's real
throughput. Every pod here has a single `eth0`, so the query above is correct as it
stands; if that ever changes, sum per timestamp first. Plain `aggregateWindow(fn: sum)`
is not the fix, since it would also sum consecutive samples across time:

```flux
  |> group(columns: ["pod", "_time"])
  |> sum()
  |> group(columns: ["pod"])
  |> sort(columns: ["_time"])
  |> aggregateWindow(every: v.windowPeriod, fn: mean, createEmpty: false)
```

### Traffic per service over the window (Bar gauge / Table panel)

Total bytes moved in the selected range, per service — the "who is chatty" view.

```flux
from(bucket: "monitoring")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement == "podman_pod_network")
  |> filter(fn: (r) => r._field == "rx_bytes" or r._field == "tx_bytes")
  |> group(columns: ["pod", "pod_id", "interface", "_field"])   // one real counter each
  |> increase()
  |> last()
  |> group(columns: ["pod", "_field"])                          // then collapse
  |> sum(column: "_value")
  |> pivot(rowKey: ["pod"], columnKey: ["_field"], valueColumn: "_value")
```

Unlike the rate panel, this one keeps `pod_id` **in** the group key until after
`increase()`, and only collapses afterwards. `increase()` walks a table row by row, so
it has to see one namespace's counter at a time; merge two of them first and it is
reading interleaved rows from two different counters. Summing the per-namespace totals
afterwards is what makes a pod recreated mid-window contribute both halves of its
traffic.

Set the unit to *bytes(SI)*.

### Dropped and errored packets (Time series panel)

Non-zero drops on a pod interface mean the service is losing traffic — worth a panel of
its own even though it is normally a flat zero.

```flux
from(bucket: "monitoring")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement == "podman_pod_network")
  |> filter(fn: (r) => r._field =~ /_(errors|dropped)$/)
  |> group(columns: ["podman_user", "pod", "_field"])
  |> derivative(unit: 1m, nonNegative: true)
```

### Collector health (Stat panel)

`pods_reported` dropping below `pods` for longer than one interval means pods are down
or the namespace could not be read; `rates` staying below `interfaces` means the state
cache is not surviving between runs.

```flux
from(bucket: "monitoring")
  |> range(start: v.timeRangeStart, stop: v.timeRangeStop)
  |> filter(fn: (r) => r._measurement == "podman_pod_network_collector")
  |> filter(fn: (r) =>
       r._field == "pods" or r._field == "pods_reported"
       or r._field == "interfaces" or r._field == "rates")
  |> last()
```

## Tuning

- **Cadence** — `telegraf_interval` in
  [roles/podman/telegraf/defaults/main.yml](../roles/podman/telegraf/defaults/main.yml),
  60 s by default, shared with the other inputs of the same agent. It is also the
  window each rate is averaged over: a 60 s sample flattens a burst that lasted five
  seconds into a sixtieth of its height. Shorten it if short spikes have to be visible;
  the counters are unaffected either way.
- **Timeout** — `telegraf_pod_network_timeout` (20 s). The collector forks `podman`
  twice, which is well past the exec input's 5 s default on a loaded host.
- **Rate gap tolerance** — `--max-gap`, 900 s. Above it the collector emits no rate
  rather than smearing an outage across an average. Raise it alongside
  `telegraf_interval` if the interval ever goes past a few minutes.
- **Per-pod, not per-container** — network namespaces are per pod, so per-container
  numbers do not exist to be collected. Split a service into separate pods if its
  containers need to be told apart on the wire.
