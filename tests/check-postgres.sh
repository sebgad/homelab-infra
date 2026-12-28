#!/bin/bash
# Checks roles/podman/deploy-app/tasks/check-postgres.yml: a pod may only start
# with its database share mounted and a database in it. Uses real mounts, in a
# user namespace of its own. Needs ansible and unprivileged user namespaces.
#
#   bash tests/check-postgres.sh
set -euo pipefail

if [ "${1:-}" != inside ]; then
  exec unshare --user --map-root-user --mount bash "$0" inside
fi

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'umount "$work/mounted" "$work/empty"; rm -rf "$work"' EXIT
mkdir -p "$work"/{mounted,empty,local/18/docker,share/18/docker,share-empty}
echo 18 >"$work/share/18/docker/PG_VERSION"
echo 18 >"$work/local/18/docker/PG_VERSION"
mount --bind "$work/share" "$work/mounted"
mount --bind "$work/share-empty" "$work/empty"

check() { # <description> <ok|refused> <directory> [ansible options...]
  local what=$1 expected=$2 dir=$3 log result=ok
  shift 3
  log=$(ansible localhost -m ansible.builtin.include_role -a "name=podman/deploy-app tasks_from=check-postgres" \
    -e "postgres_mount_point=$dir" "$@" 2>&1 </dev/null) || result=refused
  if [ "$result" = refused ] && ! grep -q "$dir" <<<"$log"; then result="failed for another reason"; fi
  if [ "$result" = "$expected" ]; then echo ok; else
    printf 'FAIL %s: %s\n%s\n' "$what" "$result" "$(tail -15 <<<"$log")"
  fi >"$work/result.${what//[ ,]/-}"
}
check "mounted, with a database" ok "$work/mounted" &
check "mounted, but empty" refused "$work/empty" &
check "a database, but not mounted" refused "$work/local" &
check "missing directory" refused "$work/missing" &
check "empty on purpose" ok "$work/empty" -e allow_empty_database=true &
check "not mounted, empty allowed" refused "$work/local" -e allow_empty_database=true &
wait

passed=$(cat "$work"/result.* | grep -cx ok || true)
cat "$work"/result.* | grep -vx ok || true
echo "$passed of 6 passed"
[ "$passed" = 6 ]
