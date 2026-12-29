#!/bin/bash
# Checks playbooks/roundcube/templates/webserver/nginx.conf.j2 against the real
# Roundcube image: its scripts, styles and images have to load, and private files
# must not. Roundcube serves them all through static.php/<path>, which only works
# when nginx passes the part after .php on. No database, so only what comes
# before it is tested. Needs podman and ansible.
#
#   bash tests/roundcube-webserver.sh
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
roundcube=${ROUNDCUBE_IMAGE:-docker.io/roundcube/roundcubemail:1.7.x-fpm-alpine-nonroot}
nginx=${NGINX_IMAGE:-docker.io/library/nginx:stable-alpine}
work=$(mktemp -d)
pod=roundcube-test-$$
trap 'podman pod rm -f -t 0 "$pod" >/dev/null 2>&1 || true; podman volume rm "$pod" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

ANSIBLE_LOCALHOST_WARNING=False ansible localhost -c local -m ansible.builtin.template \
  -a "src=$repo/playbooks/roundcube/templates/webserver/nginx.conf.j2 dest=$work/nginx.conf mode=0644" >/dev/null

podman pod create --name "$pod" -p 127.0.0.1::80 >/dev/null
podman run -d --pod "$pod" --name "$pod-php" --user 0 -v "$pod:/var/www/html" --entrypoint sh "$roundcube" \
  -c 'cp -r /usr/src/roundcubemail/. /var/www/html/ && echo secret >/var/www/html/config/config.inc.php && exec php-fpm -R' >/dev/null
podman run -d --pod "$pod" --name "$pod-nginx" -v "$pod:/var/www/html" \
  -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro,z" "$nginx" >/dev/null
url=http://$(podman port "$pod-nginx" 80/tcp)
for ((i = 0; i < 60; i++)); do
  podman exec "$pod-nginx" sh -c 'nc -z 127.0.0.1 9000 && nc -z 127.0.0.1 80' 2>/dev/null && break
  sleep 0.5
done

passed=0; total=0
check() { # <path> <expected status and type>
  local got
  got=$(curl -s -m 10 -o /dev/null -w '%{http_code} %{content_type}' --path-as-is "$url$1")
  total=$((total + 1))
  if [[ $got == $2 ]]; then passed=$((passed + 1)); else echo "FAIL $1: expected \"$2\", got \"$got\""; fi
}

check /static.php/skins/elastic/styles/styles.min.css "200 text/css*"
check /static.php/skins/elastic/ui.min.js "200 text/javascript*"
check "/static.php/program/js/app.min.js?s=1" "200 text/javascript*"
check /static.php/plugins/jqueryui/js/jquery-ui.min.js "200 text/javascript*"
check /static.php/skins/elastic/images/logo.svg "200 image/svg+xml*"
check /static.php/skins/elastic/fonts/roboto-v29-regular.woff2 "200 font/woff2*"
check /static.php/skins/elastic/watermark.html "200 text/html*"
check /static.php/skins/elastic/missing.css "404 *"
# The page Roundcube shows in an empty message pane. Without the path nginx falls
# back to index.php, which puts the whole mailbox in there, again and again.
total=$((total + 1))
if curl -s -m 10 "$url/static.php/skins/elastic/watermark.html" | cmp -s - \
  <(podman exec "$pod-php" cat /var/www/html/skins/elastic/watermark.html); then passed=$((passed + 1)); else echo "FAIL watermark.html is another page"; fi

# Private files, directly and through static.php.
for path in config/config.inc.php config/defaults.inc.php ../config/config.inc.php composer.json logs/errors.log \
  SQL/pgsql.initial.sql bin/update.sh vendor/autoload.php; do
  check "/static.php/$path" "40[034] *"
  got=$(curl -s -m 10 --path-as-is "$url/$path" | grep -c '^secret$' || true)
  total=$((total + 1))
  if [ "$got" = 0 ]; then passed=$((passed + 1)); else echo "FAIL /$path is served"; fi
done
check /missing.php "404 *"
check /missing.php/skins/elastic/ui.min.js "404 *"

echo "$passed of $total passed"
[ "$passed" = "$total" ]
