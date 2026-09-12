# Where the Nextcloud passwords live

The vault is the source of truth. Getting there took an outage, because the
same password used to exist in three places and only two of them were being
updated.

## The mechanism

Nextcloud reads any environment variable whose name starts with `NC_` as a
system config value, and `Config::getValue()` checks those **before**
`config.php`. They are kept in a separate cache that `writeData()` never
serialises, so unlike anything written into `config.php` they cannot drift and
cannot be silently overwritten by an upgrade or by `occ`. The key name follows
the variable name exactly, so `NC_dbpassword` sets `dbpassword`.

This only works because the image leaves php-fpm's `clear_env = no` (in
`/usr/local/etc/php-fpm.d/docker.conf`). With the default `clear_env = yes` the
workers would never see the container environment.

`NC_` carries flat strings only, so a nested value like the redis block cannot
come through it. For that one the image ships `config/redis.config.php`, which
builds the block from `REDIS_HOST` and `REDIS_HOST_PASSWORD`. Every
`*.config.php` is read after `config.php` and merged over it, so that file
decides even when `config.php` still holds an older password. Nextcloud merges
all config files into one array before writing, so a copy of the redis password
can reappear in `config.php` on any config write. It is inert: the file always
wins on the next read.

## What that means per secret

| Secret | Where it decides | Safe to rotate in the vault alone |
| --- | --- | --- |
| `database_user_pw` | `NC_dbpassword`, plus MariaDB's stored grant | No, see below |
| `redis_pw` | `REDIS_HOST_PASSWORD`, redis reads it at start | Yes |
| `cool_pw` | Collabora reads it at start | Yes |
| `database_root_pw` | MariaDB's stored grant only | No |
| `talk_*` | the talk container reads them at start | Yes, restart both ends |

## Rotating the database password

MariaDB keeps its own copy in the data directory and does not re-read
`MARIADB_PASSWORD` after the first start, so changing the vault alone gives you
a pod whose database refuses every connection. The order is:

```bash
# 1. change it in the database first, from inside the pod
podman exec -it nextcloud-database mariadb -u root -p \
  -e "ALTER USER 'nextadmin'@'%' IDENTIFIED BY '<new>'; FLUSH PRIVILEGES;"

# 2. then put the same value in the vault and republish the secret
ansible-vault edit inventories/production/group_vars/nextcloud/vault.yml
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/nextcloud/nextcloud.yml \
  --tags podman-user-setup,podman-secrets --ask-vault-password

# 3. restart the pod so both containers pick the new secret up
systemctl --user restart nextcloud
```

`database_root_pw` currently does not match the database. Recovering it means
starting MariaDB with `--skip-grant-tables`, which is a deliberate maintenance
window, not part of a deploy.

## If the vault entry is ever lost again

`config.php` is the authoritative copy of what the data expects. Print the two
values and put them back:

```bash
podman exec -u www-data nextcloud-backend php -r \
  '$CONFIG=[]; include "/var/www/html/config/config.php";
   echo "database_user_pw: ", $CONFIG["dbpassword"] ?? "(now from NC_dbpassword)", "\n",
        "redis_pw: ", $CONFIG["redis"]["password"] ?? "(now from REDIS_HOST_PASSWORD)", "\n";'
```

Once the `config-secrets` tag has run, `dbpassword` is gone from `config.php`
and the podman secret is the only copy on Nextcloud's side. Read it back with
`podman secret inspect nextcloud --showsecret`.
