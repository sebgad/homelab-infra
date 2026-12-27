#!/bin/bash
# Checks that systemd notices every certificate cert-push.sh sends, also when
# several arrive in quick succession: temporary units of the user, with the
# pattern from playbooks/podman_servers/certificate-drop.yml, start the real
# cert-install.sh. Needs openssl, rsync, rrsync and a systemd user session.
#
#   bash tests/cert-watch.sh [rounds]
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
rounds=${1:-6}
work=$(mktemp -d)
unit=cert-watch-test-$$
trap 'systemctl --user stop "$unit.path" "$unit.service" 2>/dev/null || true
      systemctl --user reset-failed "$unit.path" "$unit.service" 2>/dev/null || true; rm -rf "$work"' EXIT

names=(a.test b.test c.test d.test)
mkdir "$work/ca" "$work/incoming" "$work/certs"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=Test CA" \
  -keyout "$work/ca/key.pem" -out "$work/ca/ca.pem" 2>/dev/null
for name in "${names[@]}"; do
  dir=$work/source/$name
  mkdir -p "$dir"
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=test" \
    -keyout "$dir/privkey.pem" -out "$work/csr" 2>/dev/null
  openssl x509 -req -in "$work/csr" -CA "$work/ca/ca.pem" -CAkey "$work/ca/key.pem" -days 20 \
    -extfile <(printf 'subjectAltName=DNS:%s' "$name") -out "$dir/cert.pem" 2>/dev/null
  cp "$work/ca/ca.pem" "$dir/ca.pem"
  cat "$dir/cert.pem" "$dir/ca.pem" >"$dir/fullchain.pem"
done

printf '#!/bin/bash\nshift\nSSH_ORIGINAL_COMMAND="$*" exec rrsync -wo "%s/incoming"\n' "$work" >"$work/rsh"
chmod +x "$work/rsh"

glob=$(sed -n 's/^ *PathExistsGlob=//p' "$repo/playbooks/podman_servers/certificate-drop.yml")
glob=${glob/'{{ cert_drop_home }}'/$work}
limit=$(sed -n 's/^ *StartLimitIntervalSec=//p' "$repo/playbooks/podman_servers/certificate-drop.yml")
systemd-run --user --quiet --unit="$unit" --path-property="PathExistsGlob=$glob" \
  ${START_LIMIT-${limit:+-p "StartLimitIntervalSec=$limit"}} -p Type=oneshot -p "Environment=CERT_INCOMING=$work/incoming CERT_ROOT=$work/certs" \
  -p "Environment=\"CERT_ALLOWED=${names[*]}\"" \
  bash "$repo/playbooks/podman_servers/files/cert-install.sh"

missed=0
for ((round = 1; round <= rounds; round++)); do
  for name in "${names[@]}"; do
    CERT_ROOT=$work/source CERT_DEST=host: CERT_RSH=$work/rsh \
      bash "$repo/playbooks/identity_servers/files/cert-push.sh" "$name"
    sleep "0.$((RANDOM % 4))"
  done
  for ((i = 0; i < 20; i++)); do
    [ -z "$(ls -A "$work/incoming")" ] && break
    sleep 0.1
  done
  for name in "${names[@]}"; do
    cmp -s "$work/source/$name/fullchain.pem" "$work/certs/$name/fullchain.pem" || {
      missed=$((missed + 1)); echo "round $round: $name not installed"; }
  done
  rm -rf "$work"/certs/* "$work"/incoming/*
done
echo "$((rounds * ${#names[@]} - missed)) of $((rounds * ${#names[@]})) certificates installed"
[ "$missed" = 0 ]
