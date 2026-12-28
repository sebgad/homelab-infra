#!/bin/bash
# Checks how identity-server forwards HTTPS to podman-server: who gets which
# page, and whether the client's address survives both nginx servers.
#
# Renders the real templates and serves them from two nginx containers. A client
# inside lan_subnet (see vars.yml) stands for the LAN, one outside it for the
# internet. Needs podman, openssl and uv; touches nothing outside its containers.
#
#   bash tests/https-entry/run.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
# Renders and requests run side by side, this many at a time.
jobs_max=6
net=https-entry-test-$$
podman_server=10.89.77.3
identity_server=10.89.77.4
lan_client=10.89.77.9
internet_client=10.89.77.200
nginx_image=docker.io/library/nginx:stable
curl_image=docker.io/curlimages/curl:latest

cleanup() {
  podman rm -f -t 0 "$net-podman" "$net-identity" "$net-lan" "$net-internet" >/dev/null 2>&1 || true
  podman network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# Runs a command in the background, waiting while jobs_max are running.
limited() {
  while [ "$(jobs -rp | wc -l)" -ge "$jobs_max" ]; do sleep 0.05; done
  "$@" &
}

# render <template> <destination> [json with further variables]
render() { limited render_now "$@"; }
render_now() {
  local out
  mkdir -p "$(dirname "$2")"
  if ! out=$(cd "$repo" && uv run ansible localhost -m ansible.builtin.template \
    -a "src=$repo/$1 dest=$2 mode=0644" \
    -e "@$repo/roles/nginx-reverse-proxy/defaults/main.yml" -e "@$here/vars.yml" -e "${3:-{\}}" 2>&1); then
    echo "Rendering $1 failed:" >&2
    echo "$out" >&2
    touch "$work/render-failed"
  fi
}

role=roles/nginx-reverse-proxy/templates/nginx-site.conf.j2
shared=playbooks/podman_servers/templates
identity=playbooks/identity_servers/templates

# ── podman-server ────────────────────────────────────────────────────────────
p=$work/podman
listen='"nginx_https_listen": ["443 ssl", "[::]:443 ssl"], "nginx_public_https_listen": ["8443 ssl proxy_protocol"]'
render $shared/nginx.conf.j2 "$p/nginx.conf"
render $shared/proxy-protocol.conf.j2 "$p/conf.d/proxy-protocol.conf" "{\"nginx_proxy_protocol_from\": \"$identity_server\"}"
render $shared/default-server.conf.j2 "$p/sites-enabled/default-server.conf" "{$listen}"
render $shared/impressum.conf.j2 "$p/sites-enabled/impressum.conf" "{$listen, \"domain\": \"ex.test\"}"
# The template nextcloud.yml names, so this notices when it installs another one.
nextcloud=$(cd "$repo" && uv run python - <<'PY'
import yaml
plays = yaml.safe_load(open("playbooks/nextcloud/nextcloud.yml"))
site = next(t["vars"] for p in plays for t in p.get("tasks", []) if "nginx_upstream_server" in t.get("vars", {}))
own = site.get("nginx_vhost_template")
print(f"playbooks/nextcloud/templates/{own}" if own else "roles/nginx-reverse-proxy/templates/nginx-site.conf.j2")
PY
)
render "$nextcloud" "$p/sites-enabled/nextcloud.conf" \
  "{$listen, \"site_name\": \"nextcloud\", \"domain\": \"nextcloud.ex.test\", \"lan_only\": false}"
render $role "$p/sites-enabled/immich.conf" "{$listen, \"site_name\": \"immich\", \"domain\": \"immich.ex.test\", \"lan_only\": false}"
render $role "$p/sites-enabled/home.conf" "{$listen, \"site_name\": \"home\", \"domain\": \"home.int.ex.test\", \"lan_only\": true}"

# ── identity-server ──────────────────────────────────────────────────────────
i=$work/identity
listen='"nginx_https_listen": ["127.0.0.1:8443 ssl proxy_protocol"], "nginx_public_https_listen": []'
render $shared/nginx.conf.j2 "$i/nginx.conf" '{"nginx_stream_enabled": true}'
render $shared/proxy-protocol.conf.j2 "$i/conf.d/proxy-protocol.conf" '{"nginx_proxy_protocol_from": "127.0.0.1"}'
render $identity/https-entry.conf.j2 "$i/stream.d/https-entry.conf"
render $identity/default-server.conf.j2 "$i/sites-enabled/default-server.conf" "{$listen}"
# Who may open /admin comes from the playbook itself.
admin=$(cd "$repo" && uv run python - <<'PY'
import json, yaml
plays = yaml.safe_load(open("playbooks/vaultwarden/vaultwarden.yml"))
site = next(t["vars"] for p in plays for t in p.get("tasks", []) if "nginx_lan_only_locations" in t.get("vars", {}))
print(json.dumps({k: v for k, v in site.items() if k.startswith("nginx_lan_")})[1:-1])
PY
)
render $role "$i/sites-enabled/vaultwarden.conf" \
  "{$listen, \"site_name\": \"vaultwarden\", \"domain\": \"vaultwarden.ex.test\", \"lan_only\": false, $admin}"
render $role "$i/sites-enabled/authentik.conf" "{$listen, \"site_name\": \"authentik\", \"domain\": \"authentik.ex.test\", \"lan_only\": false}"

wait
[ ! -e "$work/render-failed" ] || exit 1

# What Ansible's "backup: true" leaves behind while a playbook runs, and for good
# if the run is cut off. nginx must not load it as a second default server.
for site in "$p" "$i"; do
  cp "$site/sites-enabled/default-server.conf" "$site/sites-enabled/default-server.conf.62325.2026-12-28@10:00:00~"
done

# ── Backends: say which server answered and which client nginx saw ───────────
mkdir -p "$work/certs"
for host in podman identity; do
  cat > "$work/$host/sites-enabled/backends.conf" <<CONF
server {
    listen 127.0.0.1:9001;
    listen 127.0.0.1:9002;
    listen 127.0.0.1:9980;
    location / { return 200 "$host-server port=\$server_port upgrade=\$http_upgrade host=\$http_host client=\$http_x_real_ip"; }
}
CONF
done
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ex.test \
  -keyout "$work/certs/privkey.pem" -out "$work/certs/fullchain.pem" 2>/dev/null
openssl dhparam -dsaparam -out "$work/certs/dhparam.pem" 2048 2>/dev/null
chmod -R a+rX "$work"

start() { # <podman|identity> <address>
  local streams=()
  [ -d "$work/$1/stream.d" ] && streams=(-v "$work/$1/stream.d:/etc/nginx/stream.d:ro")
  podman run -d --name "$net-$1" --network "$net" --ip "$2" \
    -v "$work/$1/nginx.conf:/etc/nginx/nginx.conf:ro" \
    -v "$work/$1/conf.d:/etc/nginx/conf.d:ro" \
    -v "$work/$1/sites-enabled:/etc/nginx/sites-enabled:ro" \
    -v "$work/certs:/certs:ro" -v "$work/certs:/etc/nginx/certs:ro" \
    "${streams[@]}" "$nginx_image" >/dev/null
  sleep 1
  if ! podman exec "$net-$1" nginx -t >"$work/$1.log" 2>&1; then
    echo "nginx on $1-server does not start:" >&2
    podman logs "$net-$1" 2>&1 | tail -5 >&2
    exit 1
  fi
}
podman network create --subnet 10.89.77.0/24 "$net" >/dev/null
start podman $podman_server
start identity $identity_server
for from in lan internet; do
  [ $from = lan ] && address=$lan_client || address=$internet_client
  podman run -d --name "$net-$from" --network "$net" --ip "$address" \
    --entrypoint sleep "$curl_image" 600 >/dev/null
done

# ── Requests ─────────────────────────────────────────────────────────────────
mkdir "$work/results"
checks=0

# check <what> <from: lan|internet|podman> <expected status or "tls"> <expected text> <curl arguments...>
check() {
  checks=$((checks + 1))
  limited check_now "$work/results/$(printf %03d $checks)" "$@"
}
check_now() {
  local result=$1 what=$2 from=$3 want_code=$4 want_text=$5 address out code
  shift 5
  case $from in
    lan) address=$lan_client ;;
    podman) address=$podman_server ;;
    *) address=$internet_client ;;
  esac
  want_text=${want_text//CLIENT/client=$address}
  out=$(podman exec "$net-$from" curl -sk -m 5 -w '\n%{http_code} %{exitcode}' "$@" || true)
  code=$(tail -n1 <<<"$out")
  case $code in
    "000 35") code=tls ;;
    *) code=${code% *} ;;
  esac
  if [ "$code" = "$want_code" ] && grep -qF -- "$want_text" <<<"$out"; then
    echo ok >"$result"
  else
    echo "FAIL $what, from the $from: expected $want_code \"$want_text\", got: $(tr '\n' ' ' <<<"$out" | cut -c1-200)" >"$result"
  fi
}
at() { echo --resolve "$1:443:$2"; }

for from in internet lan; do
  [ $from = lan ] && lan_only=200 || lan_only=403

  for name in nextcloud immich; do
    check "$name through identity-server" $from 200 "podman-server port=9001 upgrade= host=$name.ex.test CLIENT" \
      $(at $name.ex.test $identity_server) https://$name.ex.test/
  done
  for name in authentik vaultwarden; do
    check "$name on identity-server" $from 200 "identity-server port=9001 upgrade= host=$name.ex.test CLIENT" \
      $(at $name.ex.test $identity_server) https://$name.ex.test/
  done
  check "the apex through identity-server" $from 404 "" $(at ex.test $identity_server) https://ex.test/

  # Collabora and the Talk signaling server have ports of their own.
  for route in hosting/discovery=9980 standalone-signaling/api/v1/welcome=9002; do
    check "nextcloud /${route%=*}" $from 200 "port=${route#*=} " \
      $(at nextcloud.ex.test $identity_server) https://nextcloud.ex.test/${route%=*}
  done

  # Without the Upgrade header Collabora refuses to open a document.
  for route in cool/ws cool/some-document/ws; do
    check "the websocket at /$route" $from 200 "port=9980 upgrade=websocket " --http1.1 -H "Upgrade: websocket" \
      $(at nextcloud.ex.test $identity_server) "https://nextcloud.ex.test/$route?WOPISrc=x"
  done

  # Pages for the LAN only, on otherwise public names.
  check "vaultwarden /admin" $from $lan_only "" $(at vaultwarden.ex.test $identity_server) https://vaultwarden.ex.test/admin
  check "Collabora admin console" $from $lan_only "" \
    $(at nextcloud.ex.test $identity_server) https://nextcloud.ex.test/browser/dist/admin/admin.html

  # Names identity-server must not forward.
  check "an internal name on identity-server" $from tls "" $(at home.int.ex.test $identity_server) https://home.int.ex.test/
  check "an unknown public name on identity-server" $from tls "" $(at nope.ex.test $identity_server) https://nope.ex.test/
  check "no name on identity-server" $from tls "" https://$identity_server/

  # A public name in the TLS handshake, another one in the request.
  for host in home.int.ex.test vaultwarden.ex.test; do
    check "TLS name nextcloud, Host $host" $from 421 "" \
      $(at nextcloud.ex.test $identity_server) -H "Host: $host" https://nextcloud.ex.test/
  done
  check "TLS name vaultwarden, Host home.int" $from 421 "" \
    $(at vaultwarden.ex.test $identity_server) -H "Host: home.int.ex.test" https://vaultwarden.ex.test/

  # podman-server itself.
  check "port 8443 without a PROXY header" $from tls "" \
    --resolve nextcloud.ex.test:8443:$podman_server https://nextcloud.ex.test:8443/
  check "an internal name on podman-server" $from $lan_only "" $(at home.int.ex.test $podman_server) https://home.int.ex.test/
  check "a public name on podman-server" $from 200 "podman-server port=9001 upgrade= host=nextcloud.ex.test CLIENT" \
    $(at nextcloud.ex.test $podman_server) https://nextcloud.ex.test/
done

# podman-server is inside lan_subnet, but a break-in there must not reach the
# admin page. The page itself stays open to it, for the apps' logins.
check "vaultwarden /admin" podman 403 "" $(at vaultwarden.ex.test $identity_server) https://vaultwarden.ex.test/admin
check "vaultwarden" podman 200 "identity-server port=9001 upgrade= host=vaultwarden.ex.test CLIENT" \
  $(at vaultwarden.ex.test $identity_server) https://vaultwarden.ex.test/

wait
# A check that wrote no result counts as failed too.
passed=$(cat "$work/results/"* | grep -cx ok || true)
cat "$work/results/"* | grep -vx ok || true
echo "$passed of $checks passed"
[ "$passed" -eq "$checks" ]
