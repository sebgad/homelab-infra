#!/bin/bash
# Installs the certificates identity-server has pushed. Runs as root, started by
# cert-install.path as soon as a "<name>.ready" file appears. Tested by
# tests/cert-install.sh and tests/cert-watch.sh.
#
#   CERT_INCOMING  one directory per certificate: {privkey,fullchain,cert,ca}.pem.
#                  Sent last, next to it: an empty "<name>.ready". "_wildcard."
#                  stands for "*."
#   CERT_ROOT      where the certificates live, one directory per name
#   CERT_ALLOWED   the names accepted, separated by spaces
#   CERT_GROUP     group of the installed files (optional)
#
# The sender may only write to CERT_INCOMING and is not trusted beyond that: the
# files are copied first and checked afterwards, so they cannot change in
# between. A drop that fails a check goes to "rejected" next to CERT_INCOMING,
# and the certificate in use stays.
set -uo pipefail
shopt -s nullglob
umask 077

files=(privkey fullchain cert ca)
rejected=$(dirname "$CERT_INCOMING")/rejected
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
status=0

# Prints why the copied files must not be installed for this name.
problem() { # <name> <directory>
  local name=$1 dir=$2 file host blocks parsed
  for file in "${files[@]}"; do
    if [ -L "$dir/$file.pem" ] || [ ! -f "$dir/$file.pem" ]; then
      echo "$file.pem is missing or not a regular file"
      return
    fi
  done
  if [ "$(openssl pkey -in "$dir/privkey.pem" -pubout 2>/dev/null)" != \
    "$(openssl x509 -in "$dir/fullchain.pem" -noout -pubkey 2>/dev/null)" ] ||
    ! openssl pkey -in "$dir/privkey.pem" -noout 2>/dev/null; then
    echo "the key does not belong to the certificate"
    return
  fi
  # acme.sh writes fullchain.pem as cert.pem followed by ca.pem. Comparing what
  # openssl can read of them finds a file that was cut off anywhere.
  blocks=$(grep -c -- "-----BEGIN CERTIFICATE-----" "$dir/fullchain.pem")
  parsed=$(certificates "$dir/fullchain.pem")
  if [ "$parsed" != "$(certificates "$dir/cert.pem" "$dir/ca.pem")" ] ||
    [ "$(wc -l <<<"$parsed")" != "$blocks" ] || [ "$blocks" -lt 2 ]; then
    echo "fullchain.pem is incomplete"
    return
  fi
  if ! openssl x509 -in "$dir/fullchain.pem" -noout -checkend 0 >/dev/null; then
    echo "the certificate has expired"
    return
  fi
  host=${name/#\*./any.}
  if ! openssl x509 -in "$dir/fullchain.pem" -noout -checkhost "$host" | grep -q "does match"; then
    echo "the certificate is not valid for $name"
  fi
}

# One line per certificate in the files: subject, serial number and issuer.
certificates() {
  local file
  for file in "$@"; do
    openssl crl2pkcs7 -nocrl -certfile "$file" 2>/dev/null |
      openssl pkcs7 -print_certs -text -noout 2>/dev/null |
      grep -A1 "Serial Number" | tr -d ' \n' | sed 's/SerialNumber:/\n/g; s/--//g' | sed '/^$/d'
    echo
  done | sed '/^$/d'
}

reject() { # <drop> <reason>
  echo "Rejected $(basename "$1"): $2" >&2
  mkdir -p "$rejected"
  rm -rf "${rejected:?}/$(basename "$1")"
  [ ! -d "$1" ] || mv "$1" "$rejected/"
  status=1
}

for ready in "$CERT_INCOMING"/*.ready; do
  drop=${ready%.ready}
  # First, so that a certificate sent meanwhile starts this script again.
  rm -f "$ready"
  name=$(basename "$drop")
  name=${name/#_wildcard./\*.}

  if [[ " $CERT_ALLOWED " != *" $name "* ]]; then
    reject "$drop" "unknown name"
    continue
  fi

  copy=$(mktemp -d -p "$staging")
  for file in "${files[@]}"; do
    cp -P "$drop/$file.pem" "$copy/" 2>/dev/null
  done
  reason=$(problem "$name" "$copy")
  if [ -n "$reason" ]; then
    reject "$drop" "$reason"
    continue
  fi

  target=$CERT_ROOT/$name
  mkdir -p -m 0750 "$target"
  if ! for file in "${files[@]}"; do
    mode=0644
    [ "$file" = privkey ] && mode=0640
    install -m "$mode" ${CERT_GROUP:+-g "$CERT_GROUP"} "$copy/$file.pem" "$target/.$file.pem.new" || break
  done || [ ! -s "$target/.ca.pem.new" ]; then
    rm -f "$target"/.*.pem.new
    reject "$drop" "could not write to $target"
    continue
  fi
  for file in "${files[@]}"; do
    mv -f "$target/.$file.pem.new" "$target/$file.pem"
  done
  rm -rf "$drop"
  echo "Installed $name"

  if [ -f "$target/post_install.sh" ] && ! sh "$target/post_install.sh"; then
    echo "Installed $name, but its post_install.sh failed" >&2
    status=1
  fi
done

exit $status
