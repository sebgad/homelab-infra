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
     --ask-vault-password

   # on podman-server, as the nextcloud user
   systemctl --user restart nextcloud
   podman exec nextcloud-postgres pg_isready -U nextadmin -d nextcloud
   ```

## The window

```bash
podman exec -u www-data nextcloud-backend php occ maintenance:mode --on

screen -S nc-convert
podman exec -it -u www-data nextcloud-backend sh -c \
  'php occ db:convert-type --all-apps --clear-schema --chunk-size=10000 \
     --port=5432 --password="$NC_dbpassword" pgsql nextadmin localhost nextcloud'
```

The password comes from the variable the container already holds, so it never
reaches a shell history on the host, and the conversion target is by
construction the same value the application uses. The five minute cron entry
needs no attention: `cron.php` exits immediately while maintenance mode is on.

## After

The converter writes the new connection into `config.php`, including a fresh
copy of the password. Let the playbook take that copy back out, then let the
schema tools run once more against Postgres:

```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/nextcloud/nextcloud.yml \
  --tags podman-user-setup,config-secrets --ask-vault-password

podman exec -u www-data nextcloud-backend php occ db:add-missing-primary-keys
podman exec -u www-data nextcloud-backend php occ db:add-missing-indices
podman exec -u www-data nextcloud-backend php occ maintenance:mode --off
podman exec -u www-data nextcloud-backend php occ status
podman exec -u www-data nextcloud-backend php occ setupchecks
```

`notify_push` is enabled but its push binary is not running anywhere; if it is
ever started it reads `config.php` and follows the move on its own.

## Rollback

Nothing has written to MariaDB, so going back is a config edit:

```bash
podman exec -u www-data nextcloud-backend php occ config:system:set dbtype --value=mysql
podman exec -u www-data nextcloud-backend php occ config:system:set dbhost --value=nextcloud
podman exec -u www-data nextcloud-backend php occ config:system:set dbname --value=nextcloud
podman exec -u www-data nextcloud-backend php occ config:system:set dbuser --value=nextadmin
podman exec -u www-data nextcloud-backend php occ maintenance:mode --off
```

Those are the values in use today, `nextcloud` being the pod's own name. The
password needs no change: it is the same secret on both sides. If Postgres
is too broken for `occ` to boot at all, edit those four keys directly in
`config.php` on the NFS share instead - it is read before any database
connection is made.

## Cleanup, once it has proven itself

Leave MariaDB in the pod for a couple of weeks. Removing it is one commit: drop
the `database` container and the `database-entrypoint` and `database-lib`
datasets from the manifest and the group vars, then destroy the ZFS datasets by
hand. `database_root_pw` disappears with it, since the Postgres user is created
as a superuser and there is no second account to keep a password for, and
`occ config:system:delete mysql.utf8mb4` clears the last setting that only ever
meant something to MariaDB.
