# Moving Vaultwarden from MariaDB to PostgreSQL

Vaultwarden has no converter of its own — nothing like Nextcloud's
`occ db:convert-type`. What it does have is a Diesel migration set per backend,
so it will build a complete, correct PostgreSQL schema on its own if it is
pointed at an empty database. That splits the move cleanly in two:

1. **Vaultwarden creates the schema**, by starting a throwaway container
   against the empty Postgres. Nothing else does it as reliably — the schema
   then matches the one the running binary expects, by construction.
2. **pgloader copies the rows**, in `data only` mode, so it never touches that
   schema.

Both engines have to be up at the same time for step 2, which is why the pod
carries a `postgres` container next to `database` for the length of the move.
The MariaDB dataset is never written during the copy, so it stays as the way
back.

## What is actually being copied

Exact counts, taken on 2026-09-17. Note the `COUNT(*)`:
`information_schema.tables.table_rows` is an InnoDB *estimate* and is wrong
here by enough to matter — it reports `sso_users` as empty when it holds four
rows, and the migrations table as 42 when it holds 55.

| | |
| --- | --- |
| Whole schema | 2.7 MB, 29 tables |
| Rows carried over | 1,558, in 15 non-empty tables |
| Largest tables | `ciphers` 677, `ciphers_collections` 409, `folders_ciphers` 319, `devices` 74 |

This is a small database. The copy itself takes under a second; the window is
dominated by restarting containers, not by moving data. Nothing here needs
`screen`.

`__diesel_schema_migrations` is deliberately excluded from the copy: the
schema-creating run in step 1 already filled it, with the same 55 rows, and
overwriting it would achieve nothing.

## The three things that need care

**pgloader looks for a target schema named after the source database.**
Vaultwarden's tables live in `public`, so without
`ALTER SCHEMA 'vaultwarden' RENAME TO 'public'` pgloader stops immediately with
`failed to find schema "vaultwarden" in target catalog`.

**`data only` still drops and recreates the foreign keys.** The run logs
`Drop Foreign Keys 68` / `Create Foreign Keys 34` and a page of
`constraint ... does not exist, skipping` warnings, which reads like damage. It
is not: comparing the result against a schema built by Vaultwarden and never
touched by pgloader, the 210 constraints, their names, the indexes and every
column definition come back identical. The warnings are pgloader trying the
names MySQL would have used before falling back to the ones that are there.

**`data only` also reports every type it would have chosen.** Before copying,
pgloader computes the mapping it would have used had it created the tables and
logs each difference against the columns Vaultwarden actually made — around
eighty lines of `Source column ... is casted to type "char" which is not the
same as "character varying"`. It is not changing anything; the existing column
type governs and pgloader casts into it. `char` to `varchar`/`text` is equal or
wider, and the `bigint` to `integer` columns are enum-ish (`atype`, `status`,
`device_type`) or six-figure iteration counts, nowhere near 2^31.

The one in that list that could have mattered is `timestamptz` against
`timestamp without time zone`, because both containers run `TZ: Europe/Berlin`
and a shifted timestamp would survive a row-count check unnoticed. It does not
shift: pgloader normalises the MySQL datetime as text and lets the target
column parse it. Confirmed on the real data on 2026-09-17 by comparing
`MIN`/`MAX` of `ciphers.created_at` and `updated_at` across both engines — the
rehearsal could not settle it, having run UTC on both sides.

The first two were found by rehearsing the whole migration locally against the
same three images, with a seeded database rather than on the real one.

## Before the window

1. Snapshot the MariaDB dataset on the NFS server, so the rollback does not
   depend on the containers behaving:
   `kubernetes-fast/vaultwarden/database/data`.
2. Deploy the new container and its dataset. This is additive: Postgres
   initialises an empty cluster, Vaultwarden keeps talking to MariaDB, and
   nothing else changes.

   ```bash
   ansible-playbook -i inventories/production/hosts.ini \
     playbooks/vaultwarden/vaultwarden.yml \
     --tags podman-user-setup,create-zfs-datasets,create-nfs-mounts,deploy-app,podman-kube-start \
     --vault-password-file scripts/vault-password.sh
   ```

   `podman-user-setup` has to be in that list even though the user has existed
   for years. It is the only tag on the tasks in `roles/podman/user` that set
   `podman_user_uid` and `podman_subuid_start`, and the play that hands those
   two across to the NFS server runs under `create-zfs-datasets`. Leave it out
   and the run dies there on `HostVarsVars has no attribute
   podman_subuid_start`, before touching anything. It is idempotent: the user
   module is a no-op, and the `usermod --add-subuids` calls are guarded on the
   mapping not already existing.

   Then, on podman-server:

   ```bash
   export XDG_RUNTIME_DIR=/run/user/$(id -u vaultwarden)
   sudo -u vaultwarden -E podman exec vaultwarden-postgres \
     pg_isready -U vaultwarden -d vaultwarden
   ```

Everything below ran on podman-server (Vaultwarden moved to identity-server on
2026-12-28). `podman` is the vaultwarden user's, so
either prefix each command with
`sudo -u vaultwarden XDG_RUNTIME_DIR=/run/user/$(id -u vaultwarden)` or drop
into a shell as that user first; the commands are written bare for readability.

## The window

**Stop the writes.** Only the backend — MariaDB and Postgres have to stay up,
so this is not `systemctl --user stop vaultwarden`, which would take the whole
pod down. An explicit `podman stop` sticks even though the pod's restart policy
is `always`:

```bash
podman stop vaultwarden-backend
```

**Let Vaultwarden build the target schema.** Same image as the real backend, in
the same pod so `127.0.0.1` reaches Postgres, on a spare port so it does not
collide with the backend's, and with volatile storage so it writes nothing to
the real `/data`:

```bash
podman run --rm --pod vaultwarden --name vw-schema \
  -e DATABASE_URL='postgresql://vaultwarden:PASSWORD@127.0.0.1:5432/vaultwarden' \
  -e ROCKET_PORT=8090 -e I_REALLY_WANT_VOLATILE_STORAGE=true \
  docker.io/sebgad/vaultwarden-alpine-updated:latest
```

Wait for `Rocket has launched`, then Ctrl-C. `PASSWORD` is `database_user_pw`
— the same value MariaDB already holds, which is the point of giving both
engines the same key. Confirm the schema arrived: 29 tables, and no sequences
to reset afterwards, because this schema has none.

```bash
podman exec vaultwarden-postgres psql -U vaultwarden -d vaultwarden -tAc \
  "SELECT count(*) FROM information_schema.tables WHERE table_schema='public';
   SELECT count(*) FROM pg_class WHERE relkind='S';"
```

**Copy the rows.** The password is read straight out of the MariaDB
container's environment into a shell variable, so it is never typed and never
written to a file. The outer heredoc is quoted, so `$PW` survives the host
shell untouched and is expanded by bash inside the pgloader container:

```bash
PW=$(podman exec vaultwarden-database printenv MARIADB_PASSWORD)

podman run --rm -i --pod vaultwarden --entrypoint bash \
  -e PW="$PW" docker.io/dimitri/pgloader:latest <<'SH'
cat > /tmp/vw.load <<EOF
LOAD DATABASE
     FROM      mysql://vaultwarden:${PW}@127.0.0.1:3306/vaultwarden
     INTO postgresql://vaultwarden:${PW}@127.0.0.1:5432/vaultwarden

 WITH data only, truncate, disable triggers, batch rows = 1000

ALTER SCHEMA 'vaultwarden' RENAME TO 'public'

EXCLUDING TABLE NAMES MATCHING '__diesel_schema_migrations'
;
EOF
pgloader /tmp/vw.load
SH

unset PW
```

Expect `Total import time ✓` with an error count of 0. `disable triggers`
issues `ALTER TABLE ... DISABLE TRIGGER ALL`, which needs a superuser — the
`POSTGRES_USER` is one, so this works without a second account.

If pgloader cannot authenticate, the likely cause is a password that is not
URL-safe. pgloader parses those two lines as URIs, so a `@`, `:`, `/` or `%` in
the value has to be percent-encoded here. (The `database_url` in the vault may
already carry it encoded, in which case the raw environment value above is not
what that string contains.)

## Verify before switching

Compare exact counts, table by table, with the backend still stopped so
neither side can drift:

```bash
for t in attachments ciphers ciphers_collections collections devices \
         emergency_access favorites folders folders_ciphers organizations \
         org_policies sso_users twofactor users users_collections \
         users_organizations; do
  m=$(podman exec vaultwarden-database sh -c \
      "mariadb -u vaultwarden -p\"\$MARIADB_PASSWORD\" -N -B \
       -e 'SELECT COUNT(*) FROM \`$t\`' vaultwarden" 2>/dev/null)
  p=$(podman exec vaultwarden-postgres psql -U vaultwarden -d vaultwarden \
      -tAc "SELECT COUNT(*) FROM \"$t\";")
  [ "$m" = "$p" ] && echo "ok   $t $m" || echo "DIFF $t mysql=$m pg=$p"
done
```

Everything should match, with no exceptions — unlike the Nextcloud move, there
is nothing writing in the background and no table the application rebuilds by
itself.

Counts alone would not catch a timezone shift, so check the timestamps too. All
four values must match to the second:

```bash
podman exec vaultwarden-database sh -c \
  "mariadb -u vaultwarden -p\"\$MARIADB_PASSWORD\" -N -B \
   -e 'SELECT MIN(created_at), MAX(created_at), \
              MIN(updated_at), MAX(updated_at) FROM ciphers' vaultwarden"

podman exec vaultwarden-postgres psql -U vaultwarden -d vaultwarden -tAF'\t' -c \
  "SELECT min(created_at), max(created_at), \
          min(updated_at), max(updated_at) FROM ciphers;"
```

## The switch

Only the scheme in `database_url` changes. The host, port, database name and
user are the same on both sides, and so is the password:

```
mysql://vaultwarden:…@127.0.0.1:3306/vaultwarden
postgresql://vaultwarden:…@127.0.0.1:5432/vaultwarden
```

Use `127.0.0.1`, not `localhost`: to the MySQL client `localhost` means a unix
socket, which is why the current value cannot simply have its scheme swapped
in place if it uses the name.

```bash
ansible-vault edit inventories/production/group_vars/vaultwarden/vault.yml
```

Then redeploy and start. `deploy-app` rewrites the podman secret, which is what
carries the new URL into the container:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/vaultwarden/vaultwarden.yml \
  --tags deploy-app,podman-kube-start --vault-password-file scripts/vault-password.sh
```

Check the log for `Rocket has launched` with no migration output — the schema
is already at the current revision, so Diesel should have nothing to run — then
log in, open a cipher, and confirm 2FA still prompts.

## Rollback

Nothing wrote to MariaDB during the move, so going back is the same single
string, in reverse: put the `mysql://` URL back in the vault and redeploy with
the same two tags. It loses whatever was written to Postgres after the switch,
which is the price of going back at all.

## Cleanup

Done on 2026-09-17, in the same evening as the move. The `database` container
and its autoupdate annotation are out of the manifest, the `database-data` and
`database-entrypoint` mounts are out of `vaultwarden_datasets` in both
inventories, and the stale `bind-mount-options` annotation went with them - it
named a path under `/opt/pods` that this deployment stopped using, and the only
container that ever bind-mounted a database directory is gone.

Two things do not follow from the group vars, because `roles/storage/nfs` only
ever adds:

- The fstab lines and live mounts for `.../storage/database-{data,entrypoint}`
  are still on podman-server. Dropping them from `vaultwarden_datasets` stops
  Ansible managing them; it does not unmount them. Remove by hand when
  convenient, and the export on the NFS server with them.
- `database_root_pw` is no longer read by anything and can come out of the
  vault. The Postgres user is a superuser, so there is no second account left
  to keep a password for.

The ZFS datasets `kubernetes-fast/vaultwarden/database/{data,entrypoint}` are
deliberately kept. Nothing mounts or serves them, but they stay on the NFS
server so the backups keep them, and they are the only remaining copy of the
MariaDB data. Destroying them is a separate, deliberate act - as is deleting
the `@pre-postgres-2026-09-17` snapshot taken before the window.
