#!/usr/bin/env bash
# Checks which servers the system playbooks reach without --limit. They upgrade
# packages and may reboot, and identity-server takes every login and all access
# from the internet down with it. Runs nothing, only lists hosts. Needs ansible.
#
#   bash tests/system-playbooks.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
passed=0; total=0

cat >"$work/hosts.ini" <<'I'
[podman_servers]
podman_server
[identity_servers]
identity_server
I

reaches() { # <playbook> <hosts...>: the playbook must cover these and no others
  local got
  total=$((total + 1))
  got=$(ansible-playbook -i "$work/hosts.ini" --list-hosts "playbooks/$1" 2>"$work/error" </dev/null |
    grep -oE '^ +(podman|identity)_server$' | sort -u | xargs)
  if [ "$got" = "${*:2}" ]; then passed=$((passed + 1)); else
    echo "FAILED: $1 reaches \"$got\" instead of \"${*:2}\""
    grep -m3 -iE 'error|not found' "$work/error"
  fi
}

reaches podman_servers/setup-system.yml podman_server
reaches podman_servers/podman-server-sites.yml podman_server
reaches identity_servers/setup-system.yml identity_server
reaches identity_servers/identity-server-sites.yml identity_server
echo "$passed of $total passed"
[ "$passed" = "$total" ]
