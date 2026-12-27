#!/bin/bash
# Sends one certificate to podman-server, where cert-install.sh checks and
# installs it. Called by the certificate's post_install.sh after each renewal.
#
#   cert-push <name>
#
#   CERT_ROOT  where the certificates live (default /srv/certs)
#   CERT_DEST  rsync destination (default certdrop@podman-server:)
#   CERT_RSH   remote shell with its options
set -euo pipefail

name=$1
source=${CERT_ROOT:-/srv/certs}/$name
drop=${name/#\*./_wildcard.}
dest=${CERT_DEST:-certdrop@podman-server:}
rsh=${CERT_RSH:-ssh -F /etc/cert-push/ssh_config}

ready=$(mktemp -d)
trap 'rm -rf "$ready"' EXIT
touch "$ready/$drop.ready"

rsync -rL --chmod=D700,F600 -e "$rsh" \
  "$source/privkey.pem" "$source/fullchain.pem" "$source/cert.pem" "$source/ca.pem" "$dest$drop/"
# Last and on its own: it tells podman-server that the files are complete. Next to
# the directory, not in it: systemd misses files in a directory that is new.
rsync -r --chmod=F600 -e "$rsh" "$ready/$drop.ready" "$dest./"
