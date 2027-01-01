#!/usr/bin/env bash
# Checks scripts/vault-password.sh with the real age and a stub in place of
# age-plugin-yubikey: it prints exactly the password, and nothing at all if
# anything is wrong. It asks only a YubiKey that is registered and plugged in.
# Needs age, python3, ansible-vault (uv run) and script from util-linux.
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
first=AGE-PLUGIN-YUBIKEY-1VE5HYUM5YP4K27GWM0907
second=AGE-PLUGIN-YUBIKEY-1WDJKXMMWVSSX7MN9XJATMP
stranger=AGE-PLUGIN-YUBIKEY-1VYS8XARJV9HXWETJYZ30NN

# The stub speaks the plugin protocol of age (C2SP age-plugin). Its stanzas hold the
# file key in the clear, with the identity they are for. $PLUGGED lists the identities
# that are plugged in, $ASKED gets those that had to decrypt.
mkdir "$work/stub"
cat >"$work/stub/age-plugin-yubikey" <<'STUB'
#!/usr/bin/env python3
import os, sys
plugged = open(os.environ["PLUGGED"]).read().split()
mode = sys.argv[1]
if mode == "--identity":
    if "broken" in plugged:
        sys.exit("cannot reach pcscd")
    for identity in plugged:
        print("#       Serial: 1, Slot: 1\n#    Recipient: age1tag1...\n" + identity + "\n\n")
    sys.exit()

def read():
    words = sys.stdin.readline().split()[1:]
    body = ""
    while True:
        line = sys.stdin.readline().rstrip("\n")
        body += line
        if len(line) < 64:
            return words, body

def send(words, body=""):
    print("-> " + words + "\n" + body, flush=True)

identities, keys, stanzas = [], [], []
while (got := read())[0][0] != "done":
    (command, *words), body = got
    if command == "add-identity":
        identities.append(words[0])
    elif command == "wrap-file-key":
        keys.append(body)
    elif command == "recipient-stanza":
        stanzas.append((words, body))
if mode == "--age-plugin=recipient-v1":
    for identity in identities:
        send("recipient-stanza 0 stub " + identity, keys[0])
        read()
else:
    for (file, _, *owner), body in stanzas:
        if owner and owner[0] in identities:
            with open(os.environ["ASKED"], "a") as log:
                log.write(owner[0] + "\n")
            if owner[0] in plugged:
                send("file-key " + file, body)
                read()
send("done")
STUB
chmod +x "$work/stub/age-plugin-yubikey"
export PATH="$work/stub:$PATH"

# A fresh copy of the script with an inventories/ beside it. Two YubiKeys are
# registered, the first is plugged in.
setup() {
  case_name=$1
  t=$(mktemp -d "$work/case.XXXX")
  mkdir "$t/scripts" "$t/inventories"
  cp "$repo/scripts/vault-password.sh" "$t/scripts/"
  printf '# first\n%s\n# second\n%s\n' "$first" "$second" >"$t/inventories/vault-identity.txt"
  export PLUGGED=$t/plugged ASKED=$t/asked
  echo "$first" >"$PLUGGED"
  encrypt "$password\n"
}
encrypt() { # <content>: to both registered YubiKeys
  printf "$1" | age -e -i "$t/inventories/vault-identity.txt" -o "$t/inventories/vault-password.age" \
    2> >(grep -v pq-warning >&2)
}
run() { # <command...>: without a terminal, also when this test is started from one
  status=0
  setsid -w "$@" >"$t/out" 2>"$t/err" </dev/null || status=$?
}
# Runs the script on a terminal of its own. The functions act as the person there:
# each waits for the next prompt, then does something and types.
on_terminal() { # <function...>
  local count=0 step
  status=0
  : >"$t/screen"
  for step in "$@"; do
    count=$((count + 1))
    for _ in {1..50}; do
      [ "$(grep -o 'press Enter' "$t/screen" | wc -l)" -ge "$count" ] && break
      sleep 0.1
    done
    "$step"
  done | timeout 20 script -qefc "'$t/scripts/vault-password.sh' >'$t/out'" /dev/null >"$t/screen" 2>&1 || status=$?
}
plug_in_second() { echo "$second" >"$PLUGGED"; echo; }
only_enter() { echo; }
cancel() { printf '\003'; sleep 0.5; }
refused() {
  ok "fails" test "$status" -ne 0
  ok "prints nothing" test ! -s "$t/out"
  ok "names the recovery sheet" grep -qi 'recovery sheet' "$t/err"
}

setup "1 another directory"
run env -C / "$t/scripts/vault-password.sh"
ok "exit status 0" test "$status" = 0
ok "exactly the password" test "$(cat "$t/out")" = "$password"

setup "1 only the second YubiKey"
echo "$second" >"$PLUGGED"
run "$t/scripts/vault-password.sh"
ok "exactly the password" test "$(cat "$t/out")" = "$password"
ok "does not ask for the first" test "$(cat "$ASKED")" = "$second"

setup "1 both YubiKeys"
printf '%s\n' "$second" "$first" >"$PLUGGED"
run "$t/scripts/vault-password.sh"
ok "exactly the password" test "$(cat "$t/out")" = "$password"
ok "asks only the first of the file" test "$(cat "$ASKED")" = "$first"

setup "1 a registered YubiKey beside a stranger"
printf '%s\n' "$stranger" "$second" >"$PLUGGED"
run "$t/scripts/vault-password.sh"
ok "exactly the password" test "$(cat "$t/out")" = "$password"
ok "asks only the registered one" test "$(cat "$ASKED")" = "$second"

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

setup "2 encrypted for another YubiKey"
echo "$stranger" | tee "$PLUGGED" >"$t/inventories/vault-identity.txt"
run "$t/scripts/vault-password.sh"
refused

setup "2 no YubiKey plugged in"
: >"$PLUGGED"
run "$t/scripts/vault-password.sh"
refused
ok "says so" grep -q 'plugged in' "$t/err"
ok "asks none" test ! -e "$ASKED"

setup "2 plugged in when asked"
: >"$PLUGGED"
on_terminal plug_in_second
ok "exit status 0" test "$status" = 0
ok "exactly the password" test "$(cat "$t/out")" = "$password"
ok "does not show it" no grep -q "$password" "$t/screen"

setup "2 Enter without a YubiKey asks again"
: >"$PLUGGED"
on_terminal only_enter plug_in_second
ok "asked twice" test "$(grep -o 'press Enter' "$t/screen" | wc -l)" = 2
ok "exactly the password" test "$(cat "$t/out")" = "$password"

setup "2 cancelled with Ctrl+C"
: >"$PLUGGED"
on_terminal cancel
ok "fails" test "$status" -ne 0
ok "did not time out" test "$status" -ne 124
ok "prints nothing" test ! -s "$t/out"

setup "2 plugged in before the start, on a terminal"
on_terminal
ok "exactly the password" test "$(cat "$t/out")" = "$password"
ok "does not ask for it" no grep -q 'press Enter' "$t/screen"

setup "2 only a YubiKey that is not registered"
echo "$stranger" >"$PLUGGED"
run "$t/scripts/vault-password.sh"
refused
ok "says so" grep -q 'plugged in' "$t/err"
ok "asks none" test ! -e "$ASKED"

setup "2 smart card service not running"
echo broken >"$PLUGGED"
run "$t/scripts/vault-password.sh"
refused
ok "names the service" grep -q pcscd "$t/err"

# What `vault-password.sh | age -o …` leaves behind when the script fails.
for content in '' '\n'; do
  setup "2 file without a password ($content)"
  encrypt "$content"
  run "$t/scripts/vault-password.sh"
  refused
done

setup "3 age not installed"
mkdir "$t/bin"
for program in bash env dirname readlink; do ln -s "$(command -v $program)" "$t/bin/"; done
run env PATH="$t/bin" "$t/scripts/vault-password.sh"
refused

setup "3 plugin not installed"
mkdir "$t/bin"
for program in bash env dirname readlink grep age; do ln -s "$(command -v $program)" "$t/bin/"; done
run env PATH="$t/bin" "$t/scripts/vault-password.sh"
refused
ok "says so" grep -q 'age-plugin-yubikey is not installed' "$t/err"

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
