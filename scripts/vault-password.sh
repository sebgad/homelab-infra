#!/usr/bin/env bash
# Prints the vault password for Ansible. A YubiKey decrypts it, after its PIN and a
# touch. If none is plugged in, it waits for one. With several, the first one listed
# in vault-identity.txt is used. Not for calling by hand, but as a password file:
#
#   ansible-playbook … --vault-password-file scripts/vault-password.sh
#
# Without the YubiKey, use --ask-vault-password and type the password from the
# recovery sheet. See docs/admin-access.md.
# Tested by tests/vault-password.sh.
set -euo pipefail

fail() {
  echo "vault-password.sh: $1" >&2
  echo "Without the YubiKey: --ask-vault-password and the password from the recovery sheet." >&2
  exit 1
}

inventories=$(dirname "$(readlink -f "$0")")/../inventories
identity=$inventories/vault-identity.txt
encrypted=$inventories/vault-password.age

[[ ! -t 1 ]] || fail "refusing to show the password on the screen"
for program in age age-plugin-yubikey; do
  command -v "$program" >/dev/null || fail "$program is not installed"
done
for file in "$identity" "$encrypted"; do
  [[ -r $file ]] || fail "cannot read $file"
done

# Given all identities, age would ask for each missing YubiKey in turn. So it gets
# only those that are plugged in. Listing them needs no PIN.
find_usable() {
  local plugged_in
  plugged_in=$(age-plugin-yubikey --identity 2>/dev/null) ||
    fail "cannot look for YubiKeys. Is pcscd.socket running?"
  usable=$(grep '^AGE-PLUGIN-YUBIKEY-' <<<"$plugged_in" | grep -Fx -f - "$identity")
}
until find_usable; do
  { : >/dev/tty; } 2>/dev/null || fail "no YubiKey from vault-identity.txt is plugged in"
  printf 'No registered YubiKey is plugged in. Plug one in and press Enter (Ctrl+C cancels): ' >/dev/tty
  read -r _ </dev/tty || fail "no YubiKey from vault-identity.txt is plugged in"
done

# age asks for PIN and touch on the terminal itself.
password=$(age -d -i <(printf '%s\n' "$usable") "$encrypted") ||
  fail "the YubiKey could not decrypt the password. Wrong PIN, or not encrypted to this one?"
[[ -n $password ]] || fail "$encrypted holds no password. Restore it: git -C inventories checkout vault-password.age"
printf '%s\n' "$password"
