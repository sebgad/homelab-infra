#!/bin/bash
# Checks playbooks/podman_servers/files/cert-install.sh: a good certificate
# replaces the old one, anything doubtful leaves it in place. Also checks that
# playbooks/identity_servers/files/cert-push.sh delivers through rrsync, the way
# the restricted SSH key allows it. Needs openssl, rsync and rrsync.
#
#   bash tests/cert-install.sh
set -euo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/playbooks/podman_servers/files/cert-install.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

ok() { # <description> <command...>
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); else
    failed=$((failed + 1))
    echo "FAIL $case_name: $what"
  fi
}
no() { ! "$@"; }

# A small CA, so that fullchain.pem has two certificates like a real one.
mkdir "$work/ca"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=Test CA" \
  -keyout "$work/ca/key.pem" -out "$work/ca/ca.pem" 2>/dev/null

make_cert() { # <directory> <hostname> [openssl x509 validity options]
  local dir=$1 name=$2
  shift 2
  [ $# -gt 0 ] || set -- -days 20
  mkdir -p "$dir"
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=test" \
    -keyout "$dir/privkey.pem" -out "$dir/csr" 2>/dev/null
  openssl x509 -req -in "$dir/csr" -CA "$work/ca/ca.pem" -CAkey "$work/ca/key.pem" "$@" \
    -extfile <(printf 'subjectAltName=DNS:%s' "$name") -out "$dir/cert.pem" 2>/dev/null
  cp "$work/ca/ca.pem" "$dir/ca.pem"
  cat "$dir/cert.pem" "$dir/ca.pem" >"$dir/fullchain.pem"
  rm "$dir/csr"
}

# Fresh directories with "old" certificates installed for both allowed names.
setup() {
  case_name=$1
  t=$(mktemp -d "$work/case.XXXX")
  mkdir -p "$t/incoming" "$t/certs/ex.test" "$t/certs/*.int.ex.test"
  for dir in "$t/certs/ex.test" "$t/certs/*.int.ex.test"; do
    for file in privkey fullchain cert ca; do echo old >"$dir/$file.pem"; done
    echo "echo run >>'$dir/hook.log'" >"$dir/post_install.sh"
  done
}
run() {
  status=0
  CERT_INCOMING=$t/incoming CERT_ROOT=$t/certs CERT_ALLOWED="ex.test *.int.ex.test" \
    bash "$script" >"$t/log" 2>&1 || status=$?
}
rejected() { # <drop name>: installed files untouched, drop moved aside, failure reported
  ok "exit status 1" test "$status" = 1
  ok "old certificate kept" grep -qx old "$t/certs/ex.test/fullchain.pem"
  ok "old key kept" grep -qx old "$t/certs/ex.test/privkey.pem"
  ok "hook not run" test ! -e "$t/certs/ex.test/hook.log"
  ok "drop gone from incoming" test ! -e "$t/incoming/$1"
  ok "ready file gone" test ! -e "$t/incoming/$1.ready"
  ok "drop kept in rejected" test -d "$t/rejected/$1"
}
drop=incoming/ex.test

setup "valid certificate"
make_cert "$t/$drop" ex.test; touch "$t/$drop.ready"; cp -r "$t/$drop" "$t/sent"
run
ok "exit status 0" test "$status" = 0
for file in privkey fullchain cert ca; do
  ok "$file.pem installed" cmp "$t/sent/$file.pem" "$t/certs/ex.test/$file.pem"
done
ok "key mode 0640" test "$(stat -c %a "$t/certs/ex.test/privkey.pem")" = 640
ok "certificate mode 0644" test "$(stat -c %a "$t/certs/ex.test/fullchain.pem")" = 644
ok "hook run once" test "$(wc -l <"$t/certs/ex.test/hook.log")" = 1
ok "drop removed" test ! -e "$t/$drop"
ok "other certificate untouched" grep -qx old "$t/certs/*.int.ex.test/fullchain.pem"

setup "wildcard certificate"
make_cert "$t/incoming/_wildcard.int.ex.test" "*.int.ex.test"; touch "$t/incoming/_wildcard.int.ex.test.ready"
run
ok "exit status 0" test "$status" = 0
ok "installed" no grep -qx old "$t/certs/*.int.ex.test/fullchain.pem"
ok "hook run" test -e "$t/certs/*.int.ex.test/hook.log"

setup "key of another certificate"
make_cert "$t/$drop" ex.test; make_cert "$t/other" ex.test; cp "$t/other/privkey.pem" "$t/$drop/"; touch "$t/$drop.ready"
run; rejected ex.test

setup "fullchain cut off in the middle"
make_cert "$t/$drop" ex.test; truncate -s -200 "$t/$drop/fullchain.pem"; touch "$t/$drop.ready"
run; rejected ex.test

setup "fullchain without the CA certificate"
make_cert "$t/$drop" ex.test; cp "$t/$drop/cert.pem" "$t/$drop/fullchain.pem"; touch "$t/$drop.ready"
run; rejected ex.test

setup "expired certificate"
make_cert "$t/$drop" ex.test -not_before 20200101000000Z -not_after 20200201000000Z; touch "$t/$drop.ready"
run; rejected ex.test

setup "certificate for another hostname"
make_cert "$t/$drop" elsewhere.test; touch "$t/$drop.ready"
run; rejected ex.test

setup "missing file"
make_cert "$t/$drop" ex.test; rm "$t/$drop/ca.pem"; touch "$t/$drop.ready"
run; rejected ex.test

setup "name that is not allowed"
make_cert "$t/incoming/evil.test" evil.test; touch "$t/incoming/evil.test.ready"
run; rejected evil.test
ok "nothing created" test ! -e "$t/certs/evil.test"

setup "symlink instead of a file"
make_cert "$t/$drop" ex.test; mv "$t/$drop/privkey.pem" "$t/secret"; ln -s "$t/secret" "$t/$drop/privkey.pem"; touch "$t/$drop.ready"
run; rejected ex.test

setup "one bad and one good certificate"
make_cert "$t/$drop" elsewhere.test; touch "$t/$drop.ready"
make_cert "$t/incoming/_wildcard.int.ex.test" "*.int.ex.test"; touch "$t/incoming/_wildcard.int.ex.test.ready"
run; rejected ex.test
ok "good one installed" no grep -qx old "$t/certs/*.int.ex.test/fullchain.pem"

setup "transfer still running"
make_cert "$t/$drop" ex.test
run
ok "exit status 0" test "$status" = 0
ok "old certificate kept" grep -qx old "$t/certs/ex.test/fullchain.pem"
ok "drop left alone" test -e "$t/$drop/privkey.pem"

setup "failing hook"
make_cert "$t/$drop" ex.test; touch "$t/$drop.ready"; echo "exit 3" >"$t/certs/ex.test/post_install.sh"
run
ok "exit status 1" test "$status" = 1
ok "certificate installed" no grep -qx old "$t/certs/ex.test/fullchain.pem"
ok "drop removed" test ! -e "$t/$drop"

setup "ready file without a certificate"
touch "$t/$drop.ready"
run
ok "exit status 1" test "$status" = 1
ok "old certificate kept" grep -qx old "$t/certs/ex.test/fullchain.pem"
ok "ready file gone" test ! -e "$t/$drop.ready"

setup "pushed through rrsync"
make_cert "$t/source/*.int.ex.test" "*.int.ex.test"
# Stands for sshd: runs the forced command with what the client asked for.
cat >"$t/rsh" <<RSH
#!/bin/bash
shift
SSH_ORIGINAL_COMMAND="\$*" exec rrsync -wo "$t/incoming"
RSH
chmod +x "$t/rsh"
push() { CERT_ROOT=$t/source CERT_DEST=$1 CERT_RSH=$t/rsh bash "$(dirname "$script")/../../identity_servers/files/cert-push.sh" "*.int.ex.test"; }
ok "push succeeds" push host:
ok "ready file sent" test -e "$t/incoming/_wildcard.int.ex.test.ready"
run
ok "exit status 0" test "$status" = 0
ok "installed" cmp "$t/source/*.int.ex.test/fullchain.pem" "$t/certs/*.int.ex.test/fullchain.pem"
ok "cannot leave the drop directory" no push host:../

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
