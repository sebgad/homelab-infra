#!/usr/bin/env bash
# Checks how scripts/rpi-install-lite.sh handles --ssh-key: every key of the file
# reaches the Pi, and a file with anything else in it is refused. Needs ssh-keygen;
# writes to a temporary directory only.
#
#   bash tests/rpi-ssh-keys.sh
set -uo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/scripts/rpi-install-lite.sh
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
passed=0
failed=0

check() { # <description> <command...>
  local what=$1
  shift
  if "$@"; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: $what"; fi
}

for name in one two; do ssh-keygen -q -t ed25519 -N "" -C "$name" -f "$t/$name"; done
one=$(<"$t/one.pub")
two=$(<"$t/two.pub")

# The function that reads the file, and the part of the first-boot script that
# installs the keys, with a stub for the tool of Raspberry Pi OS.
sed -n '/^read_ssh_keys() {/,/^}/p' "$script" >"$t/read.sh"
sed -n '/^# ---- ssh ----/,/^# ---- wlan ----/p' "$script" >"$t/firstboot.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >%q\n' "$t/arguments" >"$t/imager"
chmod +x "$t/imager"
check "read_ssh_keys exists" test -s "$t/read.sh"
check "the first-boot part exists" test -s "$t/firstboot.sh"

read_keys() { # <file>: what the Pi would get, as bash code, in $t/keys
  rm -f "$t/keys"
  bash -c 'set -uo pipefail; log() { :; }; die() { echo "$*" >&2; exit 1; }
    source "$1"; SSH_KEYS=(); read_ssh_keys "$2"; declare -p SSH_KEYS' \
    _ "$t/read.sh" "$1" >"$t/keys" 2>"$t/error"
}
first_boot() { # runs the part with the keys from $t/keys; $t/arguments: what it passed on
  rm -f "$t/arguments"
  (cat "$t/keys"; printf 'IMAGER_CUSTOM=%q\n' "$t/imager"; cat "$t/firstboot.sh") | bash
}
passes_on() { diff <(printf '%s\n' "$@") "$t/arguments" >/dev/null 2>&1; }
refused() { ! read_keys "$1" && [[ -s $t/error ]]; }

read_keys "$t/one.pub"
first_boot
check "one key" passes_on enable_ssh -k "$one"

printf '# a comment\n%s\n\n%s\r\n' "$one" "$two" >"$t/both"
read_keys "$t/both"
first_boot
check "two keys, without comments, empty lines and carriage returns" passes_on enable_ssh -k "$one" "$two"

printf '%s\n%s' "$one" "$two" >"$t/no-newline"
read_keys "$t/no-newline"
first_boot
check "the last line without a line break" passes_on enable_ssh -k "$one" "$two"

echo 'SSH_KEYS=()' >"$t/keys"
first_boot
check "no key: password login" passes_on enable_ssh -p

printf '%s\nssh-ed25519 broken\n' "$one" >"$t/broken"
check "a broken second key is refused" refused "$t/broken"
check "a private key is refused" refused "$t/one"
: >"$t/empty"
check "a file without a key is refused" refused "$t/empty"
check "a missing file is refused" refused "$t/missing"

check "does not pick a key by itself" bash -c '! grep -q "\.ssh/id_\*\.pub" "$1"' _ "$script"
check "the script has no syntax errors" bash -n "$script"

echo "$passed passed, $failed failed"
[[ $failed -eq 0 ]]
