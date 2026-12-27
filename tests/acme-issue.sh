#!/usr/bin/env bash
# Runs the task of roles/acme-certificate that issues a certificate against a
# stand-in for acme.sh, and checks how the timer unit is written. Needs ansible.
#
#   bash tests/acme-issue.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
passed=0; total=0
check() { # description, command...
  total=$((total + 1))
  if "${@:2}" >/dev/null 2>&1; then passed=$((passed + 1)); else echo "FAILED: $1"; fi
}

cat >"$work/acme.sh" <<'S'
#!/bin/sh
printf '%s\n' "$@" >"$(dirname "$0")/argv"
printf '%s|%s|%s\n' "$NC_Apikey" "$NC_Apipw" "$NC_CID" >"$(dirname "$0")/credentials"
S
chmod +x "$work/acme.sh"

python3 - "$work" <<'P'
import json, sys, yaml
work = sys.argv[1]
tasks = yaml.safe_load(open("roles/acme-certificate/tasks/main.yml"))
issue = next(t for t in tasks if "--issue" in json.dumps(t.get("ansible.builtin.shell", "")))
args = issue["ansible.builtin.shell"]
json.dump(args if isinstance(args, dict) else {"cmd": args}, open(f"{work}/args.json", "w"))
open(f"{work}/environment", "w").write(json.dumps(issue.get("environment", {})))
open(f"{work}/no_log", "w").write(str(issue.get("no_log", False)))
timer = next(t for t in tasks if "acme-renew.timer" in t.get("ansible.builtin.copy", {}).get("dest", ""))
open(f"{work}/timer", "w").write(timer["ansible.builtin.copy"]["content"])
P

defaults=$(python3 -c 'import json,yaml; print(json.dumps(yaml.safe_load(open("roles/acme-certificate/defaults/main.yml"))))')
cat >"$work/vars.json" <<J
{"acme_home": "$work", "acme_domain": "*.int.example.org", "acme_alt_names": ["a.example.org", "b.example.org"],
 "NETCUP_API_KEY": "key with \$HOME 'quotes' \\\\ and %s", "NETCUP_API_PASSWORD": "pass|word", "NETCUP_CID": 12345}
J
ANSIBLE_LOCALHOST_WARNING=False ansible localhost -c local -e "$defaults" -e "@$work/vars.json" \
  -m ansible.builtin.shell -a "$(cat "$work/args.json")" >"$work/output" 2>&1 </dev/null

want=$(printf '%s\n' --issue --dns dns_netcup --dnssleep 900 -d '*.int.example.org' -d a.example.org -d b.example.org)
check "acme.sh gets the names and a fixed wait" test "$(cat "$work/argv")" = "$want"
check "acme.sh gets the credentials unchanged" \
  test "$(cat "$work/credentials")" = "key with \$HOME 'quotes' \\ and %s|pass|word|12345"
# environment: ends up on sudo's command line, which sudo logs.
check "no credentials in environment:" bash -c "! grep -q NETCUP '$work/environment'"
check "no credentials in the command" bash -c \
  "! python3 -c 'import json; print(json.load(open(\"$work/args.json\"))[\"cmd\"])' | grep -q NETCUP"
check "Ansible does not log the task" grep -qx True "$work/no_log"
# Requires= in a timer starts the service at once, next to the running playbook.
check "enabling the timer does not start a renewal" bash -c "! grep -q '^Requires=' '$work/timer'"
echo "$passed of $total passed"
[ "$passed" = "$total" ]
