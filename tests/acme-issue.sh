#!/usr/bin/env bash
# Runs the task of roles/acme-certificate that issues a certificate against a
# stand-in for acme.sh, and checks how the timer unit is written and that a new
# Netcup key reaches the renewals and acme.sh's own cron job goes. Needs ansible.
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
# acme.sh saves the credentials only when it asks for a certificate, and skips
# that until one is due. A new key has to reach the renewals before.
python3 - "$work" <<'P'
import json, sys, yaml
tasks = yaml.safe_load(open("roles/acme-certificate/tasks/main.yml"))
save = [t for t in tasks if "SAVED_NC_" in json.dumps(t)]
yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": save}], open(f"{sys.argv[1]}/save.yml", "w"))
open(f"{sys.argv[1]}/save_no_log", "w").write(str(bool(save) and all(t.get("no_log") for t in save)))
P
save() {
  ansible-playbook -i localhost, -c local --diff -e "$defaults" -e "@$work/vars.json" "$work/save.yml" </dev/null 2>&1
}
# The way acme.sh reads a setting, see its _read_conf.
saved() { (eval "$(grep "^SAVED_NC_$1 *=" "$work/account.conf")"; eval "printf '%s' \"\$SAVED_NC_$1\""); }
cat >"$work/account.conf" <<'A'
DEFAULT_ACME_SERVER='https://example.org/directory'
SAVED_NC_Apikey='oldkey'
SAVED_NC_Apipw='oldpassword'
SAVED_NC_CID='1'
USER_PATH='/usr/bin'
A
chmod 0600 "$work/account.conf"
save >"$work/first"
save >"$work/second"
check "the new key replaces the saved one" test "$(saved Apikey)" = "key with \$HOME 'quotes' \\ and %s"
check "the new password too" test "$(saved Apipw)" = "pass|word"
check "and the customer number" test "$(saved CID)" = 12345
check "nothing is left of the old key" bash -c "! grep -q old '$work/account.conf'"
check "the other settings stay" test "$(grep -c -e '^DEFAULT_ACME_SERVER=' -e '^USER_PATH=' "$work/account.conf")" = 2
check "only the owner can read the file" test "$(stat -c %a "$work/account.conf")" = 600
check "a second run changes nothing" grep -q 'ok=[1-9].* changed=0 .* failed=0' "$work/second"
rm "$work/account.conf"
save >"$work/third"
check "a missing file is created, for the owner only" test "$(stat -c %a "$work/account.conf" 2>/dev/null)" = 600
check "Ansible does not log the saving" grep -qx True "$work/save_no_log"
check "nor shows a password in the diff" bash -c \
  "grep -q 'changed=[1-9]' '$work/first' && ! grep -qE 'word|quotes' '$work/first' '$work/third'"

# acme.sh installs a cron job of its own, next to the timer.
python3 - "$work" <<'P'
import json, sys, yaml
tasks = yaml.safe_load(open("roles/acme-certificate/tasks/main.yml"))
cron = [t for t in tasks if "crontab" in json.dumps(t) or "uninstall-cronjob" in json.dumps(t)]
yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": cron}], open(f"{sys.argv[1]}/cron.yml", "w"))
names = [json.dumps(t) for t in tasks]
timer = next(i for i, t in enumerate(tasks) if t.get("ansible.builtin.systemd", {}).get("name") == "acme-renew.timer")
last = bool(cron) and all(tasks.index(t) > timer for t in cron)
open(f"{sys.argv[1]}/cron_last", "w").write(str(last))
open(f"{sys.argv[1]}/install", "w").write(next(n for n in names if "acme.sh --install " in n))
P
mkdir "$work/bin"
cat >"$work/bin/crontab" <<'C'
#!/bin/sh
[ "$*" = -l ] || exit 2
[ -s "$FAKE_CRONTAB" ] || { echo "no crontab for root" >&2; exit 1; }
cat "$FAKE_CRONTAB"
C
chmod +x "$work/bin/crontab"
cron() { # <the crontab>: sets $out and leaves the arguments acme.sh got in argv
  rm -f "$work/argv"
  printf '%s' "$1" >"$work/tab"
  out=$(FAKE_CRONTAB="$work/tab" PATH="$work/bin:$PATH" ansible-playbook -i localhost, -c local \
    -e "$defaults" -e "@$work/vars.json" "$work/cron.yml" </dev/null 2>&1 | tail -3)
}
cron '5 4 * * * other-job
7 0,6,12,18 * * * "/root/.acme.sh"/acme.sh --cron --home "/root/.acme.sh" > /dev/null
'
check "acme.sh removes its cron job" grep -qx -- --uninstall-cronjob "$work/argv"
cron '5 4 * * * other-job
'
check "another cron job is left alone" bash -c "[ ! -e '$work/argv' ] && grep -q 'ok=1 .*changed=0 .*failed=0' <<<'$out'"
cron ''
check "no crontab at all is fine" bash -c "[ ! -e '$work/argv' ] && grep -q 'ok=1 .*changed=0 .*failed=0' <<<'$out'"
check "the timer runs before the cron job goes" grep -qx True "$work/cron_last"
check "a new installation gets none" grep -q -- --nocron "$work/install"

echo "$passed of $total passed"
[ "$passed" = "$total" ]
