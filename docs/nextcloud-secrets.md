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
| `database_user_pw` | `NC_dbpassword`, plus the role password Postgres stores | No, see below |
| `redis_pw` | `REDIS_HOST_PASSWORD`, redis reads it at start | Yes |
| `cool_pw` | Collabora reads it at start | Yes |
| `talk_*` | the talk container reads them at start | Yes, restart both ends |

There is no root or superuser password beside these. `nextadmin` is the
Postgres superuser, so the database has one account and one secret, which is
one of the things the move off MariaDB bought.

## Rotating the database password

Postgres stores the role's password in the cluster and never re-reads
`POSTGRES_PASSWORD` after the data directory exists, so changing the vault
alone gives you a pod whose database refuses every connection. Change it in the
database first:

```bash
# 1. in the cluster, as the superuser it already trusts
podman exec -it nextcloud-postgres psql -U nextadmin -d nextcloud \
  -c "ALTER ROLE nextadmin WITH PASSWORD 'new-value'"

# 2. then put the same value in the vault and republish the secret
ansible-vault edit inventories/production/group_vars/nextcloud/vault.yml
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/nextcloud/nextcloud.yml \
  --tags podman-user-setup,podman-secrets --vault-password-file scripts/vault-password.sh

# 3. restart the pod so both containers pick the new secret up
systemctl --user restart nextcloud
```

## If the vault entry is ever lost again

The podman secret is now the only copy of the database password: `dbpassword`
is gone from `config.php` and the redis block there is overridden by the
environment. Read the values back out of the secret and put them in the vault:

```bash
sudo -u nextcloud XDG_RUNTIME_DIR=/run/user/$(id -u nextcloud) \
  podman secret inspect nextcloud --showsecret --format '{{.SecretData}}'
```

If the secret is gone too, the redis password can be anything as long as both
sides get it, but the database password has to be reset inside Postgres as
above before Nextcloud can connect again.
