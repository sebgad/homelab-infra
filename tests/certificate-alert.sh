#!/bin/bash
# Loads the certificate alert into a throwaway Grafana with an InfluxDB behind it
# and checks which certificates it reports, and which server reads which one.
# Needs ansible, podman, curl, python3.
#
#   bash tests/certificate-alert.sh
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
pod=certificate-alert-test-$$
trap 'podman pod rm -f -t 0 "$pod" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
port=$((20000 + RANDOM % 10000))
mkdir -p "$work/provisioning"/{alerting,datasources,dashboards,plugins,access-control}

cat >"$work/vars.json" <<'V'
{"monitoring_certificate_sources": ["https://soon.test:443", "https://later.test:443", "https://silent.test:443",
                                    "https://stale.test:443", "https://expired.test:443"],
 "monitoring_certificate_local_sources": {"podman_server": "https://cockpit-ok.test:9090",
                                          "nfs_server": "https://cockpit-silent.test:9090"},
 "monitoring_certificate_days": 14, "monitoring_certificate_silent_hours": 3,
 "monitoring_grafana_alert_interval": "10s", "monitoring_grafana_alert_pending_period": "0s",
 "monitoring_grafana_alert_email": "test@example.org", "monitoring_influxdb_init_bucket": "monitoring",
 "monitoring_grafana_influxdb_datasource_uid": "test-influx"}
V
ANSIBLE_LOCALHOST_WARNING=False ansible localhost -c local -e "@$work/vars.json" -m ansible.builtin.template \
  -a "src=playbooks/monitoring/templates/grafana/alerting/certificate-alerts.yaml.j2 dest=$work/provisioning/alerting/certificate-alerts.yaml" \
  >"$work/render" 2>&1 </dev/null || { grep -m1 msg "$work/render"; echo "0 passed: the template does not render"; exit 1; }
# What each server's Telegraf is told to read.
cat >"$work/hosts.ini" <<'I'
[podman_servers]
podman_server
[nfs_servers]
nfs_server
[identity_servers]
identity_server
[other]
dns_server
I
ANSIBLE_LOCALHOST_WARNING=False ansible all -i "$work/hosts.ini" -c local -e "@$work/vars.json" \
  -e '{"host_metrics_unit": "u", "host_metrics_interval": "60s", "host_metrics_mount_points": ["/"],
       "monitoring_influxdb_url": "i", "monitoring_influxdb_token": "t", "monitoring_influxdb_init_org": "o"}' \
  -m ansible.builtin.template \
  -a "src=playbooks/monitoring/templates/host-metrics-telegraf.conf.j2 dest=$work/telegraf-{{ inventory_hostname }}.conf" \
  >"$work/render" 2>&1 </dev/null || { grep -m1 msg "$work/render"; echo "0 passed: telegraf.conf does not render"; exit 1; }
cat >"$work/provisioning/datasources/influx.yaml" <<'D'
apiVersion: 1
datasources:
  - name: influx
    uid: test-influx
    type: influxdb
    access: proxy
    url: http://127.0.0.1:8086
    jsonData: {version: Flux, organization: test, defaultBucket: monitoring}
    secureJsonData: {token: test-token}
D
chmod -R a+rX "$work"

podman pod create --name "$pod" -p "127.0.0.1:$port:3000" -p "127.0.0.1:$((port + 1)):8086" >/dev/null
podman run -d --pod "$pod" -e DOCKER_INFLUXDB_INIT_MODE=setup -e DOCKER_INFLUXDB_INIT_USERNAME=test \
  -e DOCKER_INFLUXDB_INIT_PASSWORD=test-password -e DOCKER_INFLUXDB_INIT_ORG=test \
  -e DOCKER_INFLUXDB_INIT_BUCKET=monitoring -e DOCKER_INFLUXDB_INIT_ADMIN_TOKEN=test-token \
  docker.io/library/influxdb:2 >/dev/null

now=$(date +%s)
line() { # <host> <type> <days left> <hours ago>
  echo "x509_cert,host=t,source=https://$1:443,type=$2,common_name=$1 expiry=$(($3 * 86400))i $((now - $4 * 3600))"
}
{ line soon.test leaf 13 1; line soon.test leaf 60 2; line later.test leaf 15 1; line later.test intermediate 5 1
  line stale.test leaf 60 4; line expired.test leaf -1 1
  line cockpit-ok.test leaf 60 1 | sed s/:443/:9090/; } >"$work/points"
until curl -sf "http://127.0.0.1:$((port + 1))/api/v2/write?org=test&bucket=monitoring&precision=s" \
  -H "Authorization: Token test-token" --data-binary "@$work/points"; do
  [ $(($(date +%s) - now)) -lt 40 ] || { echo "InfluxDB did not start"; exit 1; }
  sleep 0.5
done
podman run -d --pod "$pod" -v "$work/provisioning:/etc/grafana/provisioning:ro,z" \
  -e GF_AUTH_ANONYMOUS_ENABLED=true -e GF_AUTH_ANONYMOUS_ORG_ROLE=Admin \
  docker.io/grafana/grafana:latest-slim >/dev/null

# Prints the state of each certificate once the rule has been evaluated.
states() {
  curl -sf "http://127.0.0.1:$port/api/prometheus/grafana/api/v1/rules" | python3 -c '
import json, sys
rules = [r for g in json.load(sys.stdin)["data"]["groups"] for r in g["rules"]]
if not rules or not rules[0].get("alerts"): sys.exit(1)
print("health", rules[0]["health"], rules[0].get("lastError", "")[:600].replace("\n", " "), sep=" ", end="\n") if rules[0]["health"] != "ok" else print("health ok")
for a in rules[0]["alerts"]: print(a["labels"].get("source", "?"), a["state"].split(" ")[0].lower())
for a in rules[0]["alerts"]: print("#", a["annotations"].get("summary"))'
}
# The slim image fetches the InfluxDB plugin after its start; until then the rule
# has an error.
until states >"$work/states" 2>/dev/null && grep -q "^health ok" "$work/states"; do
  [ $(($(date +%s) - now)) -lt 80 ] || break
  sleep 1
done

passed=0
total=0
expect() { # <line>
  total=$((total + 1))
  if grep -qxF "$1" "$work/states"; then passed=$((passed + 1)); else echo "FAILED: expected \"$1\""; fi
}
expect "health ok"
expect "https://soon.test:443 alerting"     # 13 days
expect "https://later.test:443 normal"      # 15 days, an intermediate does not count
expect "https://silent.test:443 alerting"   # never sent anything
expect "https://stale.test:443 alerting"    # nothing for 4 hours
expect "https://expired.test:443 alerting"
expect "https://cockpit-ok.test:9090 normal"
expect "https://cockpit-silent.test:9090 alerting"
reads() { # <server> <sources...>
  local got
  total=$((total + 1))
  got=$(python3 -c '
import sys, tomllib
inputs = tomllib.load(open(sys.argv[1], "rb"))["inputs"].get("x509_cert", [])
print(*[source for i in inputs for source in i["sources"]])' "$work/telegraf-$1.conf")
  if [ "$got" = "${*:2}" ]; then passed=$((passed + 1)); else echo "FAILED: $1 reads \"$got\""; fi
}
reads identity_server https://soon.test:443 https://later.test:443 https://silent.test:443 \
  https://stale.test:443 https://expired.test:443
reads podman_server https://cockpit-ok.test:9090
reads nfs_server https://cockpit-silent.test:9090
reads dns_server
grep '^#' "$work/states" | sort -u
echo "$passed of $total passed"
[ "$passed" = "$total" ] || { cat "$work/states"; exit 1; }
