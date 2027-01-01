#!/usr/bin/env bash
# Prints the vault password for Ansible. The YubiKey decrypts it, after its PIN
# and a touch. Not for calling by hand, but as a password file:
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
command -v age >/dev/null || fail "age is not installed"
for file in "$identity" "$encrypted"; do
  [[ -r $file ]] || fail "cannot read $file"
done

# age asks for PIN and touch on the terminal itself.
password=$(age -d -i "$identity" "$encrypted") ||
  fail "could not decrypt the password. Is the YubiKey plugged in and pcscd.socket running?"
[[ -n $password ]] || fail "$encrypted holds no password. Restore it: git -C inventories checkout vault-password.age"
printf '%s\n' "$password"
