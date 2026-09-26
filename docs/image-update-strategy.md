# Container Image Update Strategy

How container images are chosen, recorded and moved in this homelab.

This answers *what to do when a newer release exists*, and where the answer is
written down.

The short version: **nothing floats — every image is named exactly, in
`group_vars`, and moving one is a deliberate edit followed by a scoped
redeploy.** Everything below is the reasoning and the migration path.

---

## Why this is needed

As of 2026-09-25 the manifests name 44 images across 15 apps. **6 carry an
orderable version tag. 38 do not.** That split produces two opposite failure
modes at once, and the homelab currently has both.

`podman kube play` follows Kubernetes pull semantics, and no manifest here sets
`imagePullPolicy`:

| tag shape | effective policy | consequence |
| --- | --- | --- |
| `:latest`, or no tag at all | `Always` | **the image moves at every pod restart** |
| any specific tag (`:17`, `:18-alpine`, `:3.13-alpine`) | `IfNotPresent` | **the image never moves again** until pulled by hand |

So roughly half the fleet changes underneath you whenever a unit restarts, with
no record of what it was before and nothing to roll back to — and the other half
is frozen at whatever was pulled on the day it was first deployed. Neither half
is a decision anyone made.

The evidence, from the running images on podman-server:

- `h2non/imaginary:latest` under Nextcloud was **built 2020-08-12** — six years old.
- `postgres:17` under Home Assistant and Paperless was built 2026-03-16.
- `home-assistant:stable` is 2026.3.4, built 2026-03-24 — about six months behind.
- `grafana:main` under Home Assistant is pinned to a **development branch tag**,
  built 2026-03-28. That is almost certainly a mistake rather than a choice.
- Authentik's `postgres:18-alpine` was built 2026-06-16 and is currently drifted:
  the tag has moved upstream and the pod has not.

None of that is visible from the repository, because the repository does not say
what runs.

> **Rebuilding podman-server from these playbooks today would not reproduce the
> host that exists.** For a machine that holds the password vault, the photo
> library and the identity provider, that is the problem worth fixing first —
> ahead of being on any particular version.

---

## Where pins belong

**In `group_vars`, one variable per image, referenced from the manifest
template.** This follows the pattern already set by `immich_version` and
`authentik_revision`, but one step further: the template says
`image: {{ paperless_image }}` and nothing else, and the pin itself is a single
line in `inventories/<env>/group_vars/<app>/env.yml`.

**Each variable holds the whole reference** — registry, repository and tag
(`ghcr.io/paperless-ngx/paperless-ngx:3.2.0`) — not just the version. That keeps
every part of the address in one place, so an image can be repointed at a mirror
or a fork without editing the manifest, and it leaves no image literals in the
template at all. Name them `<app>_<component>_image`; `<app>_image` is the app's
own container.

The payoff is that every image an app runs is named in one block, in one file,
next to the app's other settings — which is what makes the monthly bump a short
edit rather than a hunt through a 200-line manifest template.

> **The trade: these pins are not in version control.** `inventories/` is
> gitignored in its entirety — 0 files tracked — because it describes *this*
> homelab (real domain, DNS zone, host IPs, SSH users) and carries the vaults,
> and the repository is public. So `git log` is not the update history and
> `git revert` is not the rollback; the inventory's own backup is. Whatever
> backs up `inventories/` is now also what backs up the record of which image
> versions this homelab runs — worth checking that it does, and that it keeps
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

## Phase 1 — freeze reality

**Goal: record what is running. Change nothing.**

Do not pin straight to current upstream. That would be 38 simultaneous version
jumps of unknown size, and when something breaks there would be no way to tell
which one did it. Phase 1 is a no-op deploy by construction: every pin resolves
to the digest already on the host.

### Method

For each image, in order of preference:

1. **The image carries an `org.opencontainers.image.version` label** → pin to
   that version tag, then *verify* the tag resolves to the digest that is
   running before committing. About 15 of 44 images have this label.
2. **No label, no orderable tag** → pin to the running **index digest**
   (`repo@sha256:…`). Ugly but exact. Immich's Postgres already does this.
3. **The tag is a deliberate line pin** (`postgres:17`, `postgres:18-alpine`,
   `python:3.13-alpine`) → leave it. These are a considered choice: the major
   line is pinned and patches inside it float.

Verifying step 1 matters. A version label is a build-time claim, not proof that
`:3.2.0` and `:latest` are the same image today. Compare digests:

```bash
# the digest of the top-level manifest (the index, for a multi-arch image)
skopeo inspect --raw docker://ghcr.io/paperless-ngx/paperless-ngx:3.2.0 | sha256sum
```

against the running image's `RepoDigests`:

```bash
# on podman-server, from / — runuser keeps the caller's CWD and the service
# user cannot chdir into /home/podman-server
cd / && sudo runuser -u paperless -- env XDG_RUNTIME_DIR=/run/user/$(id -u paperless) \
  podman image inspect ghcr.io/paperless-ngx/paperless-ngx:latest \
  --format '{{range .RepoDigests}}{{.}} {{end}}'
```

A multi-arch image lists two digests: the architecture-specific manifest and the
index. The registry answers with the **index** digest, so that is the one to
match on and the one to pin to.

### Worked example: Paperless

Done, across
[the template](../playbooks/paperless_ngx/templates/k8s/deployment.yml.j2) and
`inventories/production/group_vars/paperless_ngx/env.yml`:

| container | before | group_vars pin | why |
| --- | --- | --- | --- |
| `backend` | `paperless-ngx:latest` | `paperless_image: "ghcr.io/paperless-ngx/paperless-ngx:3.2.0"` | label; digest verified identical |
| `tika` | `apache/tika:latest` | `paperless_tika_image: "docker.io/apache/tika:4.0.0"` | label; digest verified identical |
| `redis` | `library/redis` (untagged) | `paperless_redis_image: "docker.io/library/redis@sha256:8a1efc5f…"` | no label, no orderable tag |
| `database` | `library/postgres:17` | `paperless_postgres_image: "docker.io/library/postgres:17"` | deliberate major-line pin |
| `ai-suggest` | `library/python:3.13-alpine` | `paperless_python_image: "docker.io/library/python:3.13-alpine"` | deliberate minor-line pin |
| `gotenberg` | `gotenberg:8.37.0` | `paperless_gotenberg_image: "docker.io/gotenberg/gotenberg:8.37.0"` | already pinned, moved to a variable |

The template now carries no literal versions at all, and
`inventories/production/group_vars/paperless_ngx/env.yml` carries all six under
one commented heading.

Two of those were untagged or `:latest` and therefore on `Always` — they were
moving at every restart until now. The Redis digest pin is explicitly temporary:
Phase 2 replaces it with a version tag once Redis is looked at properly.

### The remaining worklist

Running versions and build dates as of 2026-09-25. Apps are listed worst-first by
staleness, which is also a reasonable order to work through them.

| app | images to pin | notes |
| --- | --- | --- |
| nextcloud | 8 | includes `imaginary` (2020 build) and 3 `sebgad/*` rebuilds |
| homeassistant | 6 | `grafana:main` is a dev-branch tag — fix, don't pin |
| roundcube | 3 | one `sebgad/*` rebuild |
| opencloud | 2 | both images failed to resolve locally — investigate first |
| immich | 2 | `redis`; Postgres is already digest-pinned |
| monitoring | 2 | `grafana:latest`, `influxdb:2` |
| rustdesk | 2 | both `rustdesk-server:latest`, 1.1.16 |
| vaultwarden | 2 | one `sebgad/*` rebuild |
| bentopdf, dovecot, homepage, jellyfin, netcup | 1 each | |
| authentik | 1 | `postgres:18-alpine` line pin — leave |

Two things surfaced by the probe that are not pinning work and should be handled
separately:

- **Opencloud's two images did not resolve** in the local store under the names
  the manifest uses. Worth understanding before pinning anything there.
- **`grafana:main`** should move to a release tag rather than being frozen on a
  development branch.

### Retag your own rebuilds

Four images are yours — `sebgad/nginx-stable-alpine-updated`,
`sebgad/nextcloud-fpm-alpine-updated`, `sebgad/vaultwarden-alpine-updated` — and
all are `:latest`. Tag them at build time with a date (`2026.09.25`) or a build
number. They become orderable, revertable, comparable and diagnosable.

---

## Phase 2 — update deliberately

Once the fleet is pinned, an update is a normal change:

1. Check upstream for a newer release: the registry's tags and the release notes.
2. Note the version you are moving *from* — it is about to be overwritten and
   the inventory is not in git, so nothing else records it. For anything with a
   database, take the ZFS snapshot now.
3. Bump the one variable in `group_vars`.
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

### Cadence, by tier

A uniform cadence is wrong here; the blast radius is not uniform.

| tier | apps | cadence |
| --- | --- | --- |
| internet-facing / auth / secrets | authentik, vaultwarden, nextcloud, opencloud, roundcube, dovecot, fmd, rustdesk | check weekly, apply patch and minor promptly |
| internal apps | jellyfin, paperless, immich, homeassistant, homepage, bentopdf, netcup | monthly batch window |
| stateful infrastructure | postgres, redis, influxdb | patches within the major line promptly; **majors only on purpose** |
| your own rebuilds | `sebgad/*` | your build cadence |

A database major is a migration with its own runbook
([Nextcloud](nextcloud-postgres-migration.md),
[Vaultwarden](vaultwarden-postgres-migration.md)) — and a Postgres *major* bump
has one of its own, [paperless-postgres-18-upgrade.md](paperless-postgres-18-upgrade.md),
which applies to any app on `postgres:17`. It starts with a ZFS
snapshot.

### Rollback

Rollback is putting the previous version back in `group_vars` and redeploying.
Because the inventory is not version-controlled, **the previous version is only
whatever you wrote down in step 2** — there is no `git revert` to fall back on
here. That is the sharpest edge of keeping the pins in the inventory, and the
reason step 2 is not optional.

Either way it only covers the image. It does **not** cover anything the new
version did to the data on the way past — schema migrations in particular are
usually one-way. For any app with a database, the real rollback plan is the ZFS
snapshot taken before the deploy, not the version string.

---

## What not to do

**Do not re-enable `podman auto-update`.** It was switched off deliberately (see
`56c1204`), and pinning is what makes that decision coherent rather than merely
stubborn: an unattended pull that breaks Nextcloud at 03:00, with no recorded
previous version to fall back to, is precisely the failure this strategy exists
to prevent. You decide, the playbook applies.

**Do not set `imagePullPolicy: Always` to keep things fresh.** It is the same
trade with extra steps — currency bought by giving up any idea of what is
running.

