#!/usr/bin/env bash
# Checks scripts/vault-password.sh with a software key in place of the YubiKey:
# it prints exactly the password, and nothing at all if anything is wrong.
# Needs age, ansible-vault (uv run) and script from util-linux.
#
#   bash tests/vault-password.sh
set -uo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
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

password=abcd-efgh-2345-6723
age-keygen -o "$work/key" 2>/dev/null
age-keygen -o "$work/other-key" 2>/dev/null

# A fresh copy of the script with an inventories/ beside it.
setup() {
  case_name=$1
  t=$(mktemp -d "$work/case.XXXX")
  mkdir "$t/scripts" "$t/inventories"
  cp "$repo/scripts/vault-password.sh" "$t/scripts/"
  cp "$work/key" "$t/inventories/vault-identity.txt"
  echo "$password" | age -r "$(age-keygen -y "$work/key")" -o "$t/inventories/vault-password.age"
}
run() { # <command...>
  status=0
  "$@" >"$t/out" 2>"$t/err" </dev/null || status=$?
}
refused() {
  ok "fails" test "$status" -ne 0
  ok "prints nothing" test ! -s "$t/out"
  ok "names the recovery sheet" grep -qi 'recovery sheet' "$t/err"
}

setup "1 another directory"
run env -C / "$t/scripts/vault-password.sh"
ok "exit status 0" test "$status" = 0
ok "exactly the password" test "$(cat "$t/out")" = "$password"

setup "1 symbolic link"
mkdir "$t/elsewhere"
ln -s "$t/scripts/vault-password.sh" "$t/elsewhere/link"
run "$t/elsewhere/link"
ok "exactly the password" test "$(cat "$t/out")" = "$password"

setup "2 no identity"
rm "$t/inventories/vault-identity.txt"
run "$t/scripts/vault-password.sh"
refused

setup "2 no password file"
rm "$t/inventories/vault-password.age"
run "$t/scripts/vault-password.sh"
refused

setup "2 encrypted for another key"
cp "$work/other-key" "$t/inventories/vault-identity.txt"
run "$t/scripts/vault-password.sh"
refused

# What `vault-password.sh | age -o …` leaves behind when the script fails.
for content in '' '\n'; do
  setup "2 file without a password ($content)"
  printf "$content" | age -r "$(age-keygen -y "$work/key")" -o "$t/inventories/vault-password.age"
  run "$t/scripts/vault-password.sh"
  refused
done

setup "3 age not installed"
mkdir "$t/bin"
for program in bash env dirname readlink; do ln -s "$(command -v $program)" "$t/bin/"; done
run env PATH="$t/bin" "$t/scripts/vault-password.sh"
refused

setup "4 terminal"
run script -qec "$t/scripts/vault-password.sh" /dev/null
ok "fails" test "$status" -ne 0
ok "does not show the password" no grep -q "$password" "$t/out"

setup "5 ansible-vault"
echo "secret: 1" >"$t/vault.yml"
cd "$repo" || exit 1
run uv run ansible-vault encrypt --vault-password-file "$t/scripts/vault-password.sh" "$t/vault.yml"
ok "encrypts" grep -q '^\$ANSIBLE_VAULT' "$t/vault.yml"
run uv run ansible-vault view --vault-password-file "$t/scripts/vault-password.sh" "$t/vault.yml"
ok "opens again" grep -qx 'secret: 1' "$t/out"
echo "$password" >"$t/typed"
run uv run ansible-vault view --vault-password-file "$t/typed" "$t/vault.yml"
ok "opens with the password itself, as typed from the sheet" grep -qx 'secret: 1' "$t/out"

# The sheet script stops at the stub, before it prints or removes anything.
sheet() { # <options...>: runs print-recovery-sheet.sh and records what it gives to Ansible
  cp "$repo/scripts/print-recovery-sheet.sh" "$t/scripts/"
  mkdir "$t/bin"
  printf '#!/bin/sh\necho "$*" >"%s/args"\nexit 1\n' "$t" >"$t/bin/uv"
  chmod +x "$t/bin/uv"
  run env PATH="$t/bin:$PATH" "$t/scripts/print-recovery-sheet.sh" "$@"
}

setup "6 recovery sheet with the YubiKey"
sheet
ok "uses the script" grep -q -- '--vault-password-file scripts/vault-password.sh' "$t/args"
ok "does not ask" no grep -q -- '--ask-vault-password' "$t/args"

setup "6 recovery sheet with --ask"
sheet --ask
ok "asks" grep -q -- '--ask-vault-password' "$t/args"
ok "does not use the script" no grep -q -- '--vault-password-file' "$t/args"

setup "6 recovery sheet before the change of the password"
rm "$t/inventories/vault-password.age"
sheet
ok "asks" grep -q -- '--ask-vault-password' "$t/args"

setup "6 recovery sheet with a wrong option"
sheet --aks
ok "exit status 2" test "$status" = 2
ok "does not start Ansible" test ! -e "$t/args"

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
