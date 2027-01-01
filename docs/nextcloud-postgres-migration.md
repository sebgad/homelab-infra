# Moving Nextcloud from MariaDB to PostgreSQL

Nextcloud converts its own database with `occ db:convert-type`, a row-by-row
copy run from inside the backend container. Both engines therefore have to be
up at the same time, which is why the pod carries a `postgres` container next
to `database` for the length of the move. The MariaDB dataset is never written
during the conversion, so it stays as the way back.

## What is actually being copied

| | |
| --- | --- |
| Whole schema | 3.8 GB, 252 tables, 6.3 M rows |
| Skipped, apps no longer installed | 550 MB, 19 tables, 1.2 M rows |
| Converted | about 3.3 GB and 5.1 M rows |
| Largest single table | file cache, 2.8 GB and 3 M rows |

The skipped tables are the leftovers of Memories and Recognize, neither of
which is installed any more. `db:convert-type` builds the target schema from
the apps that exist, so those tables are simply not carried over. That also
removes the one real blocker: `memories_planet_geometry` holds a MariaDB
`polygon` column with a spatial index, which has no counterpart in the
abstraction layer and would have failed the conversion.

Plan for hours, not minutes, and run it inside `screen` on podman-server.
`podman exec` dies with its SSH session, and a conversion killed halfway leaves
a partial target, recoverable only by starting again with `--clear-schema`.

## Before the window

1. Clear the two stale background job runs that keep the hourly cleanup job
   from ever reaching its pruning step. Once it runs, it drops roughly a month
   of rows from a 543,000 row table, all of which would otherwise be copied:

   ```sql
   DELETE FROM oc_job_runs
    WHERE status = 0
      AND run_id IN (107300468394938368, 110878483964088320);
   ```

2. Let the schema tools run while still on MariaDB. The converter dislikes
   tables without a primary key:

   ```bash
   podman exec -u www-data nextcloud-backend php occ db:add-missing-primary-keys
   podman exec -u www-data nextcloud-backend php occ db:add-missing-columns
   podman exec -u www-data nextcloud-backend php occ db:add-missing-indices
   ```

3. Snapshot the MariaDB and config datasets on the NFS server, so the rollback
   does not depend on the containers behaving.
4. Deploy the new container and its dataset. This is additive: Postgres
   initialises an empty cluster and nothing else changes.

   ```bash
   ansible-playbook -i inventories/production/hosts.ini \
     playbooks/nextcloud/nextcloud.yml \
     --tags podman-user-setup,create-zfs-datasets,create-nfs-mounts,k8s-manifest \
     --vault-password-file scripts/vault-password.sh

   # on podman-server, as the nextcloud user
   systemctl --user restart nextcloud
   podman exec nextcloud-postgres pg_isready -U nextadmin -d nextcloud
   ```

## The window

Two things in the command do not work as documented, both found the hard way on
2026-09-12. Neither loses data, but the procedure below is the one that works.

**Do not pass `--all-apps`.** It builds the schema from every app folder on
disk, including disabled ones, and the disabled LDAP app never registers its
container bindings, so the command dies on `Could not resolve
OCA\User_LDAP\ILDAPWrapper`. Without the flag it takes the enabled apps
instead and prints the tables it will skip, which is worth reading before
confirming. Here that was the antivirus scan cache of a disabled app plus the
orphans of apps that are no longer installed.

```bash
podman exec -u www-data nextcloud-backend php occ maintenance:mode --on

screen -S nc-convert
podman exec -it -u www-data nextcloud-backend sh -c \
  'php occ db:convert-type --clear-schema --chunk-size=10000 \
     --port=5432 --password="$NC_dbpassword" pgsql nextadmin localhost nextcloud'
```

The password comes from the variable the container already holds, so it never
reaches a shell history on the host, and the conversion target is by
construction the same value the application uses. The confirmation defaults to
no, so answer `y` rather than pressing return. The five minute cron entry needs
no attention: `cron.php` exits immediately while maintenance mode is on.

**It ends in an error, after copying everything.** The last step resets the
Postgres sequences by finding each one's owning column through a default
expression in the catalog. One sequence, `oc_jobs_id_seq`, is a leftover of an
old migration that no column uses, the lookup returns nothing, and the command
builds `SELECT MAX() FROM )` and throws. The copy is complete at that point;
what does not happen is the sequence reset and the write of the new connection
into `config.php`. Do both by hand.

Reset the sequences with generated statements rather than typed ones, and avoid
a `DO` block: its dollar quoting does not survive a paste over a terminal.

```bash
podman exec nextcloud-postgres psql -U nextadmin -d nextcloud -tA -c "SELECT format('SELECT setval(%L, GREATEST(COALESCE((SELECT MAX(%I) FROM %I),0),1), (SELECT COALESCE(MAX(%I),0) FROM %I) > 0);', s.relname, a.attname, t.relname, a.attname, t.relname) FROM pg_class s JOIN pg_depend d ON d.objid=s.oid AND d.deptype='a' JOIN pg_class t ON t.oid=d.refobjid JOIN pg_attribute a ON a.attrelid=t.oid AND a.attnum=d.refobjsubid WHERE s.relkind='S'" > /tmp/setval.sql

podman exec -i nextcloud-postgres psql -U nextadmin -d nextcloud < /tmp/setval.sql
```

One of those 171 statements fails, on that same leftover sequence: it is a
32-bit sequence while the jobs table holds snowflake ids generated in PHP. It
is attached to nothing, so the error is cosmetic. `ALTER SEQUENCE
oc_jobs_id_seq AS bigint;` silences it for good.

## Verify before switching

Compare row counts table by table. Everything should match except four, all
explained: `oc_migrations` is skipped deliberately because the target filled it
by running the migrations, `oc_job_runs` and `oc_login_address` drift because
they are written while the copy runs, and `oc_mounts` is the user mount cache,
which Nextcloud rebuilds by itself.

## The switch

Only `dbtype` changes. The host name in the config is the pod's own name, which
resolves to Postgres just as well as it did to MariaDB, and the database name
and user are identical on both sides.

```bash
podman exec -u www-data nextcloud-backend php occ config:system:set dbtype --value=pgsql
podman exec -u www-data nextcloud-backend php occ db:add-missing-primary-keys
podman exec -u www-data nextcloud-backend php occ db:add-missing-indices
podman exec -u www-data nextcloud-backend php occ maintenance:mode --off
podman exec -u www-data nextcloud-backend php occ status
podman exec -u www-data nextcloud-backend php occ files:scan --all --shallow
```

The password needs no step of its own: it lives in the environment, not in
`config.php`, and the same value works for both engines. The shallow scan sets
up each user's filesystem, which is what refills the mount cache; the remaining
entries appear as users log in.

`notify_push` is enabled but its push binary is not running anywhere; if it is
ever started it reads `config.php` and follows the move on its own.

## Rollback

Nothing wrote to MariaDB during the move, so going back is the same single
setting, in reverse:

```bash
podman exec -u www-data nextcloud-backend php occ config:system:set dbtype --value=mysql
```

It loses whatever was written to Postgres after the switch, which is the price
of going back at all. The password needs no change: it is the same secret on
both sides. If Postgres is too broken for `occ` to boot, edit `dbtype` directly
in `config.php` on the NFS share - that file is read before any database
connection is made.

## Cleanup

Done on 2026-09-12, in the same evening as the move. The `database` container
and the two MariaDB mounts are out of the manifest and the group vars, and
`database_root_pw` is out of the vault, since the Postgres user is a superuser
and there is no second account to keep a password for.

The ZFS datasets `kubernetes-fast/nextcloud/database/data` and
`.../database/entrypoint` are deliberately kept. Nothing mounts or serves them,
but they stay on the NFS server so the backups keep them, and they are the only
remaining copy of the MariaDB data. Destroying them is a separate, deliberate
act.

One leftover setting can go whenever: `occ config:system:delete mysql.utf8mb4`.
