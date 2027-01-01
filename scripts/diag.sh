#!/usr/bin/env bash
# Looks into a server with the diagnostics account: status and logs, read-only.
#
#   scripts/diag.sh podman pods immich
#   scripts/diag.sh nfs help
#
# Needs the hosts diag-podman, diag-identity, diag-nfs and diag-dns in
# ~/.ssh/config, see docs/diagnostics-account.md. Claude may run this without
# asking, so it must not pass anything on that ssh could take for an option.
set -euo pipefail

host=${1:-}
request=${*:2}
request=${request:-help}
case $host in
  podman | identity | nfs | dns) ;;
  *)
    echo "usage: $0 <podman|identity|nfs|dns> [command]" >&2
    exit 2
    ;;
esac
if [[ ! $request =~ ^[a-z] ]]; then
  echo "A command starts with a lowercase letter. Try: $0 $host help" >&2
  exit 2
fi
exec ssh -o BatchMode=yes -o ConnectTimeout=10 "diag-$host" "$request"
