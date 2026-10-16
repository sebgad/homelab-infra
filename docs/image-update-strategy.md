# Container Image Update Strategy

How container images are chosen, recorded and moved in this homelab.

This answers *what to do when a newer release exists*, and where the answer is
written down.

The short version: **every image is pinned to a release line, and podman
auto-update keeps it current inside that line.** The tag is the policy:
`postgres:18` takes every 18.x patch on its own and never becomes 19. Moving to
a new line is a deliberate edit in `group_vars` followed by a scoped redeploy.
Everything below is the reasoning and the migration path.

---

## How the pieces fit

Two mechanisms, each doing one job:

| | decides | runs |
| --- | --- | --- |
| the **tag** in `group_vars` | *how far* an image may move | when you edit it and redeploy |
| **`podman-auto-update.timer`** | *when* it moves inside that range | daily, per app user, on its own |

Every manifest carries a single pod-wide annotation, which covers every
container in the pod:

```yaml
metadata:
  annotations:
    io.containers.autoupdate: registry
```

`roles/podman/kube-unit` enables `podman-auto-update.timer` for each app's
rootless user. Podman ships the timer in `/usr/lib/systemd/user`; it fires daily
with a 15-minute random delay, and starts `podman-auto-update.service`, which:

1. asks the registry for the digest currently behind each container's tag,
2. pulls any that changed,
3. restarts the app's systemd unit, which means **the whole pod** restarts,
4. **rolls back** to the previous image if the unit fails to come back up
   (`--rollback` is on by default), and
5. prunes the images that are no longer used.

Only the timer is enabled, not the service. Enabling the service as well would
add an update run at every boot, while the pods are still starting.

Rollback in step 4 only catches a unit that *fails to start*. An app that starts
and then misbehaves is not caught — that is what keeping the line narrow is for.

To see what the next run would do, as the app's user:

```bash
podman auto-update --dry-run
```

### What a tag lets through

`registry` mode never changes the tag. It only follows the digest the tag points
at, so the shape of the tag decides everything:

| tag shape | example | what auto-update does |
| --- | --- | --- |
| floating | `:latest`, `:stable`, `:main`, untagged | follows upstream **across majors** |
| major line | `postgres:18`, `gotenberg:8`, `redis:8-alpine` | minors and patches inside the major |
| minor line | `paperless-ngx:3.2`, `python:3.13-alpine` | patches inside the minor |
| exact version | `tika:4.0.0`, `fmd-server:0.16.0-alpine` | only upstream rebuilds of that exact tag |
| digest | `…@sha256:…` | **check fails** — see below |

**The target is a line pin.** A floating tag lets a breaking major arrive
unattended overnight. An exact version opts the image out of everything but
rebuilds of that one tag until someone edits it.

**Do not pin by digest.** `podman auto-update` rejects a reference that carries
a tag and a digest together ("Docker references with both a tag and digest are
currently not supported"). The container shows as *check failed*, and the
user's `podman-auto-update.service` exits non-zero on every run. Use the most
specific tag upstream publishes instead. It resolves to the same image today,
and the check works.

---

## Why this is needed

As of 2026-09-25 the manifests name 44 images across 15 apps. **6 carry an
orderable version tag. 38 do not.** With auto-update on, the 38 follow upstream
wherever it goes, including major versions, every night, with no record of what
ran before. For a floating `:latest` that is the worst of both worlds: the image
changes without anyone deciding to, and nothing says what it was.

The evidence, from the running images on podman-server:

- `h2non/imaginary:latest` under Nextcloud was **built 2020-08-12** — six years
  old. A floating tag only moves when upstream publishes, and this one has not.
- `home-assistant:stable` is 2026.3.4, built 2026-03-24 — about six months behind.
- `grafana:main` under Home Assistant is pinned to a **development branch tag**,
  built 2026-03-28. With auto-update on, that tracks unreleased code daily. That
  is almost certainly a mistake rather than a choice.

None of that is visible from the repository, because the repository does not say
what runs.

> **Rebuilding podman-server from these playbooks today would not reproduce the
> host that exists.** For a machine that holds the password vault, the photo
> library and the identity provider, that is the problem worth fixing first —
> ahead of being on any particular version.

A line pin fixes both halves: the repository says which line runs, and the
timer keeps the host at the newest release of it.

---

## Where pins belong

**In `group_vars`, one variable per image, referenced from the manifest
template.** The template says `image: {{ paperless_image }}` and nothing else, and the pin itself is a single
line in `inventories/<env>/group_vars/<app>/env.yml`.

**Each variable holds the whole reference** — registry, repository and tag
(`ghcr.io/paperless-ngx/paperless-ngx:3.2`) — not just the version. That keeps
every part of the address in one place, so an image can be repointed at a mirror
or a fork without editing the manifest, and it leaves no image literals in the
template at all. Name them `<app>_<component>_image`; `<app>_image` is the app's
own container.

The payoff is that every image an app runs is named in one block, in one file,
next to the app's other settings — which is what makes moving a line a short
edit rather than a hunt through a 200-line manifest template.

> **The trade: these pins are not in version control.** `inventories/` is
> gitignored in its entirety — 0 files tracked — because it describes *this*
> homelab (real domain, DNS zone, host IPs, SSH users) and carries the vaults,
> and the repository is public. So `git log` is not the update history and
> `git revert` is not the rollback; the inventory's own backup is. Whatever
> backs up `inventories/` is now also what backs up the record of which image
> lines this homelab runs — worth checking that it does, and that it keeps
> more than one generation.
>
> If that is not good enough later, the way out is not to move the pins into the
> templates but to un-ignore a narrow, non-secret slice of the inventory.
> Git cannot negate a path inside an excluded directory, so it needs the
> directories re-included step by step:
>
> ```gitignore
> inventories/*
> !inventories/production/
> inventories/production/*
> !inventories/production/group_vars/
> inventories/production/group_vars/*
> !inventories/production/group_vars/*/
> inventories/production/group_vars/*/
> !inventories/production/group_vars/*/images.yml
> ```
>
> with the pins split out into a dedicated `images.yml` per app that holds
> nothing but versions. That keeps the ergonomics and gets the history back.

Image versions are the one thing in the inventory that is neither a secret nor
deployment-specific — the same version is correct whichever homelab the playbook
points at — so they are the natural candidate if that slice is ever carved out.

---

## Phase 1 — pin every image to a line

**Goal: every image on a line tag, starting from the line that is already
running.**

Do not jump to current upstream. Pin to the line of the version that runs today,
so the first deploy changes nothing but the tag. Auto-update then brings each
image to the newest patch of its line on its own, one app at a time, over the
following days — and if one of those breaks, it is one image inside a line you
already ran, not a major jump.

### Choosing the line

Pick the widest line upstream publishes that stays inside one major:

1. **Upstream publishes a major tag** (`gotenberg:8`, `postgres:18`,
   `redis:8-alpine`) → use it.
2. **Only minor tags exist** (`paperless-ngx:3.2` — there is no `:3`) → use the
   minor tag. Moving to the next minor is then a manual step, like a major.
3. **Minors are breaking in practice** (`python:3.13-alpine`) → use the minor
   tag even if a major tag exists.
4. **Only exact versions exist** (`apache/tika:4.0.0`) → pin the exact version
   and accept it will not auto-update. Put it on the manual list in Phase 2.
5. **Upstream says to pin a digest** (Immich's Postgres, which must match the
   Immich release) → find the fully specific tag that resolves to that digest
   and pin that instead. Pinning Immich's Postgres was done this way:
   `14-vectorchord0.4.3-pgvectors0.2.0@sha256:41ea…` became
   `14-vectorchord0.4.3-pgvector0.8.0-pgvectors0.2.0`. The shorter tag had
   already moved on to pgvector 0.8.1, so it was not the image running.

Check the tag exists before committing to it — not every project publishes
line tags, and the ones that do are not consistent about it:

```bash
# 200 means the tag exists; 404 means pick a narrower one
tok=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:gotenberg/gotenberg:pull" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
curl -sI -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $tok" \
  -H 'Accept: application/vnd.oci.image.index.v1+json' \
  https://registry-1.docker.io/v2/gotenberg/gotenberg/manifests/8
```

(ghcr.io works the same way with `https://ghcr.io/token?scope=repository:<repo>:pull`
and `https://ghcr.io/v2/<repo>/manifests/<tag>`.)

To find the version that is running, check the image's
`org.opencontainers.image.version` label — about 15 of 44 images have one:

```bash
# on podman-server, from / — runuser keeps the caller's CWD and the service
# user cannot chdir into /home/podman-server
cd / && sudo runuser -u paperless -- env XDG_RUNTIME_DIR=/run/user/$(id -u paperless) \
  podman image inspect ghcr.io/paperless-ngx/paperless-ngx:latest \
  --format '{{index .Labels "org.opencontainers.image.version"}}'
```

### Worked example: Paperless

Done, across
[the template](../playbooks/paperless_ngx/templates/k8s/deployment.yml.j2) and
`inventories/production/group_vars/paperless_ngx/env.yml`:

| container | before | group_vars pin | line |
| --- | --- | --- | --- |
| `backend` | `paperless-ngx:latest` | `paperless_image: "ghcr.io/paperless-ngx/paperless-ngx:3.2"` | minor — no `:3` tag upstream |
| `gotenberg` | `gotenberg:8.37.0` | `paperless_gotenberg_image: "docker.io/gotenberg/gotenberg:8"` | major |
| `redis` | `library/redis` (untagged) | `paperless_redis_image: "docker.io/library/redis:8-alpine"` | major |
| `database` | `library/postgres:17` | `paperless_postgres_image: "docker.io/library/postgres:18"` | major — moved to 18 by hand, see [paperless-postgres-18-upgrade.md](paperless-postgres-18-upgrade.md) |
| `ai-suggest` | `library/python:3.13-alpine` | `paperless_python_image: "docker.io/library/python:3.13-alpine"` | minor, on purpose |
| `tika` | `apache/tika:latest` | `paperless_tika_image: "docker.io/apache/tika:4.0.0"` | **exact** — upstream publishes no line tags |

The template carries no literal versions at all, and
`inventories/production/group_vars/paperless_ngx/env.yml` carries all six under
one commented heading.

### Worked example: Immich

Done the same way, across
[the template](../playbooks/immich/templates/k8s/deployment.yml.j2) and
`inventories/production/group_vars/immich/env.yml`. `immich_version` is gone;
each image has its own full-reference variable.

| container | before | group_vars pin | line |
| --- | --- | --- | --- |
| `server` | `immich-server:{{ immich_version }}` (`v3.2.2`) | `immich_image: "ghcr.io/immich-app/immich-server:v3"` | major — no `v3.2` tag upstream |
| `machine-learning` | `immich-machine-learning:{{ immich_version }}` | `immich_machine_learning_image: "ghcr.io/immich-app/immich-machine-learning:v3"` | major |
| `redis` | `library/redis` (untagged, 8.10.1 running) | `immich_redis_image: "docker.io/library/redis:8"` | major, same Debian base as before |
| `database` | `postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:41ea…` | `immich_postgres_image: "ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvector0.8.0-pgvectors0.2.0"` | **exact** — the vector extensions must match the release |

When this was pinned (2026-09-26), `v3` and the database tag resolved to exactly
the digests running, so for those the switch is a no-op. Redis already had a
newer 8.x pending, which the first deploy pulls.

### Where every app stands

Done for every app on 2026-09-26: no manifest names an image any more, and each
pin is an `<app>_*_image` variable in `inventories/<env>/group_vars/<app>/env.yml`.
Lines were chosen from the version running that day, and where the registry
allowed it, checked to resolve to the running image.

| app | line pins | exact (manual list) | still floating |
| --- | --- | --- | --- |
| authentik | server + ldap `2026.8`, `postgres:18-alpine` | | |
| bentopdf | | `2.8.8` — no line tags upstream | |
| dovecot | | `2.4.5` — upstream abandoned `latest-2.4` in 2025-11, no `2.4` tag | |
| fmd | | `0.16.0-alpine` — not checked, no fmd user on podman-server | |
| homeassistant | `emqx:6`, `influxdb:2`, `postgres:18`, `zigbee2mqtt:2`, `home-assistant:2026.10` | | `grafana:latest-slim` |
| homepage | `v2` | | |
| immich | `v3` ×2, `redis:8` | vector Postgres | |
| jellyfin | `12` | | |
| monitoring | `grafana:13.2`, `influxdb:2` | | |
| netcup | | `v7.0.0` — no line tags upstream | |
| nextcloud | `postgres:18`, `clamav:1.5`, `redis:8` | | `collabora/code`, `aio-talk`, 2× `sebgad/*` |
| opencloud | | | both — pod not running, investigate first |
| paperless | `3.3`, `gotenberg:8`, `redis:8-alpine`, `postgres:18`, `python:3.14-alpine` | `tika:4.1.0` | |
| roundcube | `1.7.x-fpm-alpine-nonroot`, `postgres:18-alpine` | | `sebgad/*` |
| rustdesk | `rustdesk-server:1` | | |
| vaultwarden | `postgres:18` | | `sebgad/*` |

Two pins moved what runs rather than just naming it:

- **Home Assistant's Grafana** was on `grafana:main`, a development build
  (13.0.0-dev from March). It is now on `latest-slim`, which follows every
  release, majors included — upstream publishes no slim line tag.
- **Home Assistant itself** moved from `2026.3.4` to the `2026.9` line on
  deploy. Each monthly release is its own line, so the next one is a deliberate
  move, reading its breaking changes.

What is left floating has no line tag upstream to pin to:

- **Home Assistant's `grafana:latest-slim`** — the slim variant has no line tag.

- **`collabora/code`** only publishes full build numbers (`25.04.9.1.1`).
- **`aio-talk`** only publishes date-stamped builds, and upstream ships it to
  follow Nextcloud AIO.
- **Your own `sebgad/*` rebuilds** — see below.
- **Opencloud** is not running; its rolling image has no line tags, while the
  stable `opencloudeu/opencloud` has `:4`. Decide which one before pinning.

### Tag your own rebuilds

Three images are yours — `sebgad/nginx-stable-alpine-updated`,
`sebgad/nextcloud-fpm-alpine-updated`, `sebgad/vaultwarden-alpine-updated` — and
all are `:latest`. Publish a line tag alongside `:latest` at build time (the
upstream line they are built on, e.g. `nextcloud-fpm-alpine-updated:32`) and pin
to that. Auto-update then follows your rebuilds inside the line, and a new
upstream major becomes a tag you choose to move to.

---

## Phase 2 — living with it

Once the fleet is on lines, there are two kinds of update.

### Inside the line: nothing to do

Patches and minors arrive through the timer. What is left for you is noticing
when one goes wrong:

- `journalctl --user -u podman-auto-update.service` as the app's user shows what
  was pulled, what was restarted and what was rolled back.
- A failed start is rolled back automatically, but it is **not** reported
  anywhere — the old image keeps running and the next day's run tries again.
  If an app seems stuck on an old version, this log is the first place to look.

To hold an app back for a while — a known-bad release inside the line — narrow
its tag to the exact version that works and redeploy. Widen it again when
upstream has fixed it.

### Seeing what is pending

Grafana on the monitoring stack has a **Container image updates** dashboard
(folder *Homelab*) with one row per container: `service | container |
update-status`.

| update-status | raw value | meaning |
| --- | --- | --- |
| up to date | `false` | the digest behind the tag is the one running |
| update pending | `pending` | a newer image exists inside the tag; the next timer run pulls it |
| check failed | `failed` | the registry lookup itself failed |

The data comes from each service's own Telegraf agent, which runs
`podman auto-update --dry-run --format json` hourly as that service's user and
writes the measurement `podman_auto_update` (tags `podman_user`,
`ContainerName`, `Image`, `Policy`, `Unit`; string field `Updated`). A dry run
only compares digests — it never pulls or restarts.

A container is missing from the table if it has no `io.containers.autoupdate`
annotation deployed yet, or its agent has not reported for three hours.
"Update pending" normally clears within a day, when the timer applies it. A row
that stays pending for days means the update keeps failing and being rolled
back: look at `journalctl --user -u podman-auto-update.service` as that user.

- Agent input: [roles/podman/telegraf/templates/telegraf.conf.j2](../roles/podman/telegraf/templates/telegraf.conf.j2),
  settings `telegraf_auto_update_*` in
  [roles/podman/telegraf/defaults/main.yml](../roles/podman/telegraf/defaults/main.yml)
- Dashboard: [playbooks/monitoring/templates/grafana/dashboards/](../playbooks/monitoring/templates/grafana/dashboards/),
  provisioned by `monitoring.yml` — read-only in the browser, edit the template

### Moving to a new line: deliberate

Majors — and minors, for images pinned to a minor line — are a normal change:

1. Read the release notes for the new line.
2. Note the line you are moving *from* — it is about to be overwritten and
   the inventory is not in git, so nothing else records it. For anything with a
   database, take the ZFS snapshot now.
3. Change the one variable in `group_vars`.
4. Deploy that app with its tags, scoped to what changed.
5. Verify, then move on. One app at a time: a batch that breaks tells you
   nothing about which image did it.

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/paperless_ngx/paperless_ngx.yml \
  --tags podman-user-setup,deploy-app,podman-kube-start --ask-vault-password
```

`podman-user-setup` belongs in any tagged run that reaches `deploy-app`, or the
user facts are undefined. Note that `deploy-app` runs the shared
`roles/podman/deploy-app` role, so uncommitted changes to that role ship with
whatever app you deploy — check the working tree before scoping a run.

The images pinned to an exact version (Tika, Immich's Postgres, and anything else Phase 1 could not put on a line) are the manual
list. They get no updates at all until they are edited, so check them on the
same cadence as line moves.

### Cadence, by tier

| tier | apps | line moves |
| --- | --- | --- |
| internet-facing / auth / secrets | authentik, vaultwarden, nextcloud, opencloud, roundcube, dovecot, fmd, rustdesk | check monthly, move promptly when the current line reaches end of support |
| internal apps | jellyfin, paperless, immich, homeassistant, homepage, bentopdf, netcup | when there is a reason to |
| stateful infrastructure | postgres, redis, influxdb | **majors only on purpose**, each with its own runbook |
| your own rebuilds | `sebgad/*` | your build cadence |

A database major is a migration with its own runbook
([Nextcloud](nextcloud-postgres-migration.md),
[Vaultwarden](vaultwarden-postgres-migration.md)) — and a Postgres *major* bump
has one of its own, [paperless-postgres-18-upgrade.md](paperless-postgres-18-upgrade.md),
which applies to any app on `postgres:17`. It starts with a ZFS
snapshot.

### Rollback

Inside the line, podman's own rollback covers a release that fails to start.
For a release that starts but is broken, narrow the tag to the last good exact
version and redeploy; `podman auto-update` does not keep a history, so the
last good version comes from the journal of `podman-auto-update.service`.

For a line move, rollback is putting the previous line back in `group_vars` and
redeploying. Because the inventory is not version-controlled, **the previous
line is only whatever you wrote down in step 2** — there is no `git revert` to
fall back on here.

Either way it only covers the image. It does **not** cover anything the new
version did to the data on the way past — schema migrations in particular are
usually one-way, and auto-update runs them unattended too. For any app with a
database, the real rollback plan is the ZFS snapshot, not the version string.

---

## What not to do

**Do not leave an image on a floating tag.** With auto-update on, `:latest`
means an unannounced major at some future midnight. If upstream publishes no
line tags at all, pin the exact version and put the image on the manual list.

**Do not pin a stateful service wider than its major.** A database or queue
that crosses a major on its own may not be able to read its own data
afterwards — `postgres:18` cannot open a 17 data directory at all.

**Do not set `imagePullPolicy: Always` to keep things fresh.** Auto-update is
already doing that, inside the line; `Always` adds a pull at every restart that
ignores the timer and the rollback.
