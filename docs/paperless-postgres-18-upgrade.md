# Upgrading Paperless from PostgreSQL 17 to 18

Done 2026-09-25, and written to be followed again rather than as a record.
Home Assistant followed on 2026-09-26; how that one differs is at the
[end](#home-assistant-emqx).

Changing `paperless_postgres_image` from `postgres:17` to `postgres:18` looks
like a one-line version bump. It is not. **PostgreSQL 18 cannot read a
PostgreSQL 17 data directory at all**, and the official image moved `PGDATA`
underneath it at the same time. A manual dump-and-restore is mandatory.

The first attempt at this failed and produced a silently half-populated
database. That failure is documented at the end, because the mistake is easy to
repeat and its symptom points somewhere misleading.

## What moved

| | before | after |
| --- | --- | --- |
| Server | PostgreSQL 17.9 (Debian) | PostgreSQL 18.6 (Debian) |
| `PGDATA` | `/var/lib/postgresql/data` | `/var/lib/postgresql/18/docker` |
| Mount in the manifest | `/var/lib/postgresql/data` | `/var/lib/postgresql` |
| Database size | 40 MB | 34 MB |
| Tables / FK constraints | 74 / 125 | 74 / 125 |
| Documents | 1,055 | 1,055 |
| Encoding / collation | UTF8 / `en_US.utf8` | UTF8 / `en_US.utf8` |

The dump is 4.8 MB in custom format — 750 TOC entries, 74 `TABLE DATA` entries.
Restoring it takes seconds. As with the Vaultwarden move, the window is
dominated by restarting containers, not by moving data.

The size drop from 40 MB to 34 MB is expected: a fresh restore carries no dead
tuples or index bloat.

The 3,159 files (1.1 GB) under `backend/media` are never touched by any of this.
Only the database moves.

## The four things that need care

**`PGDATA` moved, and getting it wrong fails silently.** `postgres:17` ships
`PGDATA=/var/lib/postgresql/data`; both `postgres:18` and `postgres:18-alpine`
ship `PGDATA=/var/lib/postgresql/18/docker`. If the manifest keeps mounting the
dataset at the 17 path, `PGDATA` lands inside the container's *writable layer*.
Postgres finds it empty, runs `initdb`, and `POSTGRES_DB`/`POSTGRES_USER` create
a brand-new empty database. Paperless then comes up working and empty, and that
cluster evaporates on the next pod recreate. There is no error to notice.

The fix is to mount the **parent**, `/var/lib/postgresql`, which is what
Authentik, Nextcloud and Vaultwarden already do. The layout then stops being
version-specific and the next major needs no mount change at all. Roundcube
instead mounts `/var/lib/postgresql/18/docker` explicitly; both work, but the
parent is the one to copy.

**The app must not start against the new cluster before the restore.** Paperless
runs its Django migrations on startup. Against a fresh cluster that means 152
migrations creating the whole schema, every foreign key, and a fresh
`auth_permission` id space — after which a restore has nothing clean to land in.
`podman-kube-start` starts the *whole pod*, so deploying and then restoring is
not enough; the backend has to be stopped again in between. See the failure
below.

**Restore into a side database, never over the live one.** `pg_restore` into a
database that already has a schema fails in a way that is tedious to unpick,
and dropping the live database first leaves a window with no copy at all.
Restoring into `paperless_new` and renaming afterwards has neither problem, and
doubles as verification of the dump.

**`18-alpine` is a different change and was deliberately not taken.** Alpine
switches the postgres uid from 999 to 70 — `paperless_datasets.database` sets
`owner: 999`, so it would need changing too — and swaps glibc for musl, which
has no real locale support. `datcollate` is `en_US.utf8`; under musl the
effective sort order is byte order, so "Ärztliche…" would sort after "Z" instead
of near "A", visibly reordering document lists. `postgres:18` (Debian) keeps
both, and matches Nextcloud and Vaultwarden.

> Worth settling before any app moves to Alpine: Authentik sets `owner: 70` for
> its `18-alpine` database while Roundcube sets `owner: 999` for the same image.
> Those cannot both be right.

## Procedure

Everything below runs as the `paperless` user on the podman server, with
`XDG_RUNTIME_DIR=/run/user/$(id -u paperless)` set.

**1. Snapshot the database dataset** on the NFS server:

```bash
zfs snapshot kubernetes-fast/paperless-ngx/database@pre-pg18
```

The nightly `backup-kubernetes-fast-*` snapshots cover this too, but they are up
to 24 hours old.

**2. Stop everything that writes, and dump:**

```bash
podman stop paperless-backend paperless-ai-suggest
podman exec paperless-database pg_dump -U paperless -Fc paperless \
  > /home/paperless/paperless-pg17.dump
```

Do not skip the stop: Celery writes continuously, and a dump taken underneath it
can miss rows committed after it began.

**3. Change the image and the mount path together:**

```yaml
# inventories/production/group_vars/paperless_ngx/env.yml
paperless_postgres_image: "docker.io/library/postgres:18"
```
```yaml
# playbooks/paperless_ngx/templates/k8s/deployment.yml.j2, database container
        - mountPath: /var/lib/postgresql      # was /var/lib/postgresql/data
          name: database
```

**4. Deploy, then immediately stop the app again.** The deploy starts the whole
pod, so the backend gets a chance to migrate. Stop it before restoring:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/paperless_ngx/paperless_ngx.yml \
  --tags podman-user-setup,deploy-app,podman-kube-start --ask-vault-password

podman stop paperless-backend paperless-ai-suggest
```

If the backend did manage a migration run, that is recoverable — step 5 restores
into a separate database regardless, and step 6 discards whatever it built.

**5. Restore into a side database and verify it:**

```bash
podman exec paperless-database psql -U paperless -d postgres \
  -c 'CREATE DATABASE paperless_new OWNER paperless;'
podman exec -i paperless-database pg_restore -U paperless -d paperless_new \
  --no-owner --no-privileges < /home/paperless/paperless-pg17.dump

podman exec paperless-database psql -U paperless -d paperless_new -c \
  "SELECT (SELECT count(*) FROM documents_document) AS docs,
          (SELECT count(*) FROM auth_permission)   AS perms,
          (SELECT count(*) FROM auth_user)         AS users;"
```

A clean restore prints no errors at all. Expect `docs` to be non-zero — a zero
there means the restore failed and nothing should be renamed.

**6. Swap, then start the app:**

```bash
podman exec paperless-database psql -U paperless -d postgres -c \
  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
     WHERE datname IN ('paperless','paperless_new') AND pid <> pg_backend_pid();"
podman exec paperless-database psql -U paperless -d postgres \
  -c 'ALTER DATABASE paperless RENAME TO paperless_broken;'
podman exec paperless-database psql -U paperless -d postgres \
  -c 'ALTER DATABASE paperless_new RENAME TO paperless;'

podman start paperless-backend paperless-ai-suggest
```

## Verification

```sql
SELECT count(*) FROM information_schema.tables WHERE table_schema='public';  -- 74
SELECT count(*) FROM pg_constraint WHERE contype='f';                        -- 125
SELECT count(*) FROM pg_constraint WHERE NOT convalidated;                   -- 0
SELECT count(*) FROM documents_document;                                     -- 1055
SELECT count(*) FROM auth_permission;                                        -- 182
```

Plus, specifically, that no `django-guardian` row is orphaned — this is what the
failed attempt surfaced first:

```sql
SELECT count(*) FROM guardian_userobjectpermission g
  LEFT JOIN auth_permission p ON p.id = g.permission_id WHERE p.id IS NULL;   -- 0
SELECT count(*) FROM guardian_groupobjectpermission g
  LEFT JOIN auth_permission p ON p.id = g.permission_id WHERE p.id IS NULL;   -- 0
```

`pg_constraint WHERE contype='f'` is the sharpest single check. A restore whose
constraint creation failed reports **fewer** FKs than it should while every table
still exists and the row counts look plausible — 119 instead of 125, in the
failed run.

## How the first attempt failed

Worth reading before following the procedure, because the symptom is misleading.

The deploy in step 4 started the whole pod. Paperless-backend came up against the
fresh empty cluster and applied all 152 Django migrations — `django_migrations`
showed every row stamped inside a five-second window, which is the fingerprint.
The restore then ran into a database that already had the complete schema with
every foreign key enforced.

A dump loads data first and adds constraints last. With the constraints already
in place, each `COPY` had to satisfy them against parent tables not yet loaded,
so loads failed wherever the TOC order did not match FK dependency order. The
result was a database that looked superficially fine:

| | |
| --- | --- |
| Tables | 74 — correct |
| `documents_document` | **0 rows** |
| `auth_permission` | **0 rows** |
| `documents_tag` / `_correspondent` / `_documenttype` | 18 / 85 / 18 — restored |
| `auth_user` | 7 — restored |
| Orphaned guardian rows | 86 of 86, plus 2,539 in the group table |
| FK constraints | 119, six short |

The visible error was a single foreign key complaint about
`guardian_userobjectpermission` referencing `permission_id=56`. That reads like
one corrupt row. It was not: `auth_permission` was **entirely empty**, so every
guardian row was an orphan, and the FK simply happened to be the first thing that
noticed.

**If a restore reports a foreign key violation, check whether the referenced
table has any rows at all before investigating the row it named.**

Nothing was lost — the dump was intact and the media files were never involved —
and recovery was exactly step 5 and 6 above, into a side database.

## Cleanup afterwards

- `DROP DATABASE paperless_broken;` once the UI looks right.
- `/home/paperless/paperless-pg17.dump` — the only logical PG17 backup, and it
  sits on the podman server's local disk, which is **not** on a ZFS dataset and
  therefore not in the snapshot rotation. Keep it until confident, then delete
  it; move it to `backend-export` first if you want it to survive.
- `podman rmi docker.io/library/postgres:17` — keep it as long as the dump is
  kept, since it is the only thing that can read it.
- The `@pre-pg18` snapshot, once the nightly rotation has covered the new cluster.

## Home Assistant (EMQX)

The same image and mount change, on a much smaller database. The `database`
container in the Home Assistant pod belongs to **EMQX**, not to Home Assistant:
database `homeassistant-emqx`, one table, `mqtt_user`, holding **0 rows**
(2026-09-26). EMQX's Postgres authenticator is enabled and first in its chain,
but with no users in it every login falls through to the built-in database
authenticator behind it.

That removes most of the care above:

- **Nothing needs stopping.** Nothing writes to the database, and EMQX creates
  no schema on startup, so there is no migration race.
- **Restore straight into `homeassistant-emqx`.** The fresh cluster's
  `POSTGRES_DB` creates it empty; a side database protects against an app that
  builds its own schema, which EMQX does not. If `mqtt_user` already exists, the
  restore says so loudly.
- **Rollback is the `@pre-pg18` snapshot**, plus the dump. After the move the
  dataset root held only `18/`: the 17 files were not left beside it, so putting
  `postgres:17` and the old mount back would start an empty cluster. Take the
  snapshot.

Until the restore runs, EMQX logs errors for the missing table on every login
attempt. Check that zigbee2mqtt and Home Assistant reconnect to MQTT afterwards.

As the `homeassistant` user on the podman server, with
`XDG_RUNTIME_DIR=/run/user/$(id -u homeassistant)`:

```bash
# on the NFS server
zfs snapshot kubernetes-fast/homeassistant/emqx/database@pre-pg18

# dump from 17
podman exec homeassistant-database pg_dump -U homeassistant-emqx -Fc homeassistant-emqx \
  > /home/homeassistant/homeassistant-emqx-pg17.dump

# deploy postgres:18 with the parent mount
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/homeassistant/homeassistant.yml \
  --tags podman-user-setup,deploy-app,podman-kube-start --ask-vault-password

# restore and check
podman exec -i homeassistant-database pg_restore -U homeassistant-emqx \
  -d homeassistant-emqx --no-owner --no-privileges < /home/homeassistant/homeassistant-emqx-pg17.dump
podman exec homeassistant-database psql -U homeassistant-emqx -d homeassistant-emqx -Atc \
  "SELECT version(); SELECT count(*) FROM mqtt_user;"
ls ~/k8s/storage/emqx/database/18/docker/PG_VERSION
```

The last line is the check that matters most: it proves `PGDATA` landed on the
NFS dataset, not in the container's writable layer.
