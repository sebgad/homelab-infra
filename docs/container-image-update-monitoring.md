# Container Image Update Monitoring

Which container images have a newer release waiting, shipped to the monitoring
InfluxDB by a dedicated Telegraf instance on the Podman server.

`podman auto-update` is switched off across this homelab — the
`io.containers.autoupdate` annotations are out of every manifest, so no timer
walks the pods forward. That is the point: when an image moves is an operator
decision. But it also means nothing notices when upstream ships a new release.
This is that notice.

> **Two caveats on the current setup.**
>
> Removing the annotations stops the `podman-auto-update` timer, not image
> movement in general. The quadlet units run `podman kube play`, which follows
> Kubernetes pull semantics: with no `imagePullPolicy` set, a `:latest` or
> untagged image defaults to `Always`, so a `podman-kube-start` still pulls
> whatever upstream has. Setting `imagePullPolicy: IfNotPresent`, or pinning
> the tag, is what actually freezes an image across restarts.
>
> Most manifests carry floating tags (`:latest`, `:main`, untagged), so the
> tag-comparison half of this collector is largely inert — a floating tag has
> no orderable version, and those rows report `current_is_release=false`. Only
> 6 of 44 images have an orderable tag. **Digest drift is therefore the primary
> signal and is on by default**; tag comparison is the bonus that applies to
> the handful of pinned ones.

- Playbook: [playbooks/monitoring/setup-image-update-monitoring.yml](../playbooks/monitoring/setup-image-update-monitoring.yml)
- Collector: [playbooks/monitoring/files/image-update-metrics.py](../playbooks/monitoring/files/image-update-metrics.py)
- Settings: `monitoring_image_update_*` in
  [inventories/production/group_vars/monitoring/env.yml](../inventories/production/group_vars/monitoring/env.yml)

Run `monitoring` → `setup-image-update-monitoring.yml` from the **Homelab**
sidebar (▶ on the playbook row). `setup-telegraf.yml` must have run against the
same host first — it owns the InfluxData repository and the Telegraf package,
and this play asserts rather than installs it a second time.

## How it runs

`telegraf-image-updates.service` on the `podman_servers` host calls
`/usr/local/bin/image-update-metrics` every `monitoring_image_update_interval`
(default **12h**) and writes InfluxDB line protocol to the `monitoring` bucket.

The agent config sets `round_interval = false`. Telegraf otherwise rounds the
first collection up to the next interval boundary, and at a 12h interval that
means the first data — and so anything on the dashboard — waits until midnight
or noon. With it off, a restart collects straight away and every 12h from
there. If the panel is empty right after a deploy, check that first:

```bash
journalctl -u telegraf-image-updates -n 30
```

A healthy start runs the collector within seconds. A start that logs the config
and then goes quiet is the rounding behaviour.

The agent runs as the unprivileged `telegraf` user;
`/etc/sudoers.d/telegraf-image-update-metrics` permits that one root-owned
script and nothing else. Root is needed only for the digest comparison, which
`runuser`s into each service user's rootless Podman store the same way
`podman_monitor.py` reaches per-user pods. Without it the drift series still
carries the registry side, so the wiring degrades rather than breaking.

### Why 12 hours and not hourly

The digest checks spend Docker Hub's anonymous pull budget — 100 manifest
requests per 6h per IP, **shared with real `podman pull`s from the same host**.
With drift on for everything that is 34 requests per run (34 of the 44 images
are on Docker Hub; ghcr.io and registry.gitlab.com have their own limits). At
two runs a day that is about a third of one window's budget, which leaves room
for restarts pulling images. Hourly would not fit, and would break image pulls
as collateral.

Tag listing is a catalog operation and does not count against that budget —
only the digest HEADs do. `monitoring_image_update_check_drift: false` turns
them all off, and `drift: false` on a single repository excludes just that one.
Either way you lose the signal for floating tags, which is most of them.

A full pass takes 100–120 seconds with drift on, almost all of it waiting on
registries. The Telegraf timeout is `monitoring_image_update_timeout`
(default 300s).

## What it reads

The **rendered** manifests on the host — not the Ansible variables.
Deliberately: those files are what the host will actually run, so a pin that
was committed but never deployed still shows the tag that is live. The owning
service user comes from the path, which is what makes the per-user digest
lookup possible, and holds because every app's manifest path is built from
`<app>_user_home`.

`monitoring_image_update_manifest_globs` lists **two** patterns, because the
apps do not agree on a subdirectory: most render to `k8s/deployment/`, while
nextcloud and paperless use `k8s/apps/`. Miss the second and you silently lose
the two largest services, 14 containers between them.

Parsing is line-based rather than PyYAML, to keep the collector stdlib-only
like the others in that directory. The container name is matched on its **key
column**, not on "the nearest preceding `- name:`" — `image:` does not always
follow the container's name directly. Jellyfin puts the `env:` block in
between, and in its compact style the env entry is also a `- name:`, so a
nearest-preceding rule reports that container as `TZ`. A container's `name`
and `image` keys are siblings and start at the same column; an env entry's
sits deeper.

## The policy table

`monitoring_image_update_policies` decides what counts as an available update,
keyed by repository exactly as the manifest writes it.

A repository with no entry is not unwatched: it reports `track="unknown"`, gets
no tag comparison, but **still gets digest drift**, since that defaults on. So
a newly added service is covered from its first collection, and the missing
entry shows up as a `track=unknown` row rather than as silence. Adding a policy
entry buys the tag comparison on top, which is only worth it for an image
pinned to an orderable tag.

| key | meaning |
| --- | --- |
| `track` | `patch`, `minor`, `major` or `none` — how far an update may go before it counts as available |
| `release` | regex a tag must match in full to count as a release; `(?P<ver>…)` selects the orderable part, `(?P<variant>…)` the flavour suffix |
| `drift` | HEAD the manifest and compare it with the running image, reporting a difference as an available update. **Defaults to true.** `drift: false` keeps a repository off the Docker Hub budget |

Glob keys work, which is how the three `sebgad/*` rebuilds share one entry.

**`track` is the interesting one.** Databases stay on `minor` on purpose: a new
PostgreSQL major is a migration, not an update, and a dashboard that nags about
it is a dashboard you learn to ignore. Majors are not hidden, though — they are
reported as `majors_behind` and `latest_any_tag`, so `postgres:17.11` reads as
*up to date, and by the way 18.6 exists*.

**`variant` exists because one repository is deployed several ways at once.**
`library/postgres` is `18.6` under Nextcloud and `18.6-alpine` under Authentik.
Candidates are only ever compared against tags carrying the same variant as the
one actually running, so the alpine pin is never offered a non-alpine upgrade.
The same applies to `roundcubemail`'s `-fpm-alpine-nonroot` and `python`'s
`-alpine`.

One comparator orders every tag shape here: the version is reduced to a tuple of
its integer components, which sorts semver (`8.10.1`), calendar versions
(`2026.9.3`), Collabora's five-part builds (`26.04.4.1.1`) and aio-talk's build
stamps (`20260916_075031`) correctly without special cases.

### Adding a service

Nothing is required — drift covers a new service automatically. Add an entry
only when the image is pinned to an orderable tag and you want the release
comparison as well. If you get the regex wrong the collector says so on
stderr — `running tag 'X' does not match the policy's release pattern` — and
the playbook's verify step prints everything still on `track=unknown`.

Expect that warning for every floating tag, which today is 33 of 44 images.
It is noise, not failure: those rows are carried by drift.

## Measurements

**`container_image_update`** — one point per container.

- tags: `app`, `container`, `registry`, `repository`, `current_tag`, `track`
- fields: `update_available` (0/1), `versions_behind`, `latest_tag`,
  `latest_any_tag`, `majors_behind`, `current_is_release`, `tags_seen`

`update_available`, `versions_behind` and `latest_tag` are emitted for every
container whatever its policy, so a panel can pivot the three without some rows
missing a column.

`update_available` counts releases `track` allows **and** digest drift: a
published rebuild the pod has not been restarted onto is an available update,
and for the `:latest` images it is the only one there can be — in that case
`latest_tag` reads `rebuild published`. That is what makes "does this container
need attention" answerable from this one measurement.

`current_is_release` is false when the running tag is not orderable at all
(`:latest`), which is the signal that only drift applies.

**`container_image_digest`** — every image whose policy leaves `drift` on,
which is now all of them except the digest-pinned one.

- tags: `app`, `container`, `registry`, `repository`, `tag`
- fields: `drift` (0/1), `registry_digest`, `local_digest`

`drift=1` means the registry serves something different from what the pod is
running — a new release behind a floating tag, or a rebuild of a pinned one.

The comparison is against the **set** of digests Podman reports for the local
image, not a single value. For a multi-arch image `podman image inspect
--format '{{.Digest}}'` returns the *architecture-specific* manifest digest,
while a registry HEAD answers with the *manifest list* digest; those never
match, so comparing `.Digest` alone reports drift on almost every image.
`.RepoDigests` carries both, and membership in the whole set is the honest
test.

**`container_image_update_collector`** — one point per run.

- fields: `images`, `checked`, `outdated`, `drifted`, `unknown_policy`,
  `manifests`, `errors`, `duration_ms`

`errors` counts registry failures. A rising `errors` with `outdated` stuck at a
constant is what a rate-limited or throttled run looks like.

## The dashboard panel

**Homelab Infra → Service Update Status → "Containers with an update available"**
— a table of service, container, running tag and what is available.

The dashboard lives in `grafana.db` on podman-server and is edited in the UI,
not provisioned from this repo, so the panel is not in version control. Its
query is a single pivot over `container_image_update`, filtered to
`update_available == 1`:

- `versions_behind` is folded into the Available column (`8.37.0  (+36 releases)`)
  rather than given its own, because Flux emits mixed-type columns in an order
  that depends on the data.
- Column order and display names come from an `organize` transformation for the
  same reason — Flux's own ordering is not stable across result shapes.
- The lookback is a fixed `-36h`, about three collection runs, so one missed run
  does not empty the table.

The dashboard is not in version control, so the query is kept here:

```flux
from(bucket: "monitoring")
  |> range(start: -36h)
  |> filter(fn: (r) =>
      r._measurement == "container_image_update")
  |> filter(fn: (r) =>
      r._field == "update_available" or
      r._field == "versions_behind" or
      r._field == "latest_tag")
  |> group(columns: ["app", "container", "current_tag", "_field"])
  |> last()
  |> map(fn: (r) => ({r with _value: string(v: r._value)}))
  |> keep(columns: ["app", "container", "current_tag",
                    "_field", "_value"])
  |> group()
  |> pivot(
      rowKey: ["app", "container", "current_tag"],
      columnKey: ["_field"],
      valueColumn: "_value",
  )
  |> filter(fn: (r) => r.update_available == "1")
  |> sort(columns: ["app", "container"])
  |> map(fn: (r) => ({
      service: r.app,
      container: r.container,
      running: r.current_tag,
      available:
        if r.versions_behind == "0" or r.versions_behind == "1" then
          r.latest_tag
        else
          r.latest_tag + "  (+" + r.versions_behind + " releases)",
  }))
```

Lines are kept under 70 characters on purpose — a wrapped or truncated
`pivot(` line fails with `expected RPAREN, got EOF`, which reads like a
logic error but is only a broken paste.

An empty table means everything is on its pinned version. If it is empty because
the collector died rather than because there is nothing to report,
`container_image_update_collector` stops advancing — that is the series to alert
on, not this one.

## Checking it by hand

On the Podman server:

```bash
sudo /usr/local/bin/image-update-metrics \
  --policy-file /etc/telegraf/image-update-policies.json --no-drift
```

`--no-drift` keeps a manual run off the pull budget. Add `--manifest-glob` to
point at a subset while working on a policy regex.

```bash
journalctl -u telegraf-image-updates -n 50
```

## What it does not do

It reports that a release exists, never that it is safe. Release notes,
migrations and breaking changes are still yours to read — the bump itself stays
a commit to the `*_version` variable and a `deploy-app` run.
