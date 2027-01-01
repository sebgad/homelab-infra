#!/usr/bin/env bash
# Checks roles/admin-keys on temporary home directories: it adds the admin keys,
# leaves other keys alone and removes old ones only when that is safe. Then it
# logs in to an sshd on 127.0.0.1 with a key from a vault. Needs the venv (uv sync),
# sshd and ssh-keygen, no root.
#
#   bash tests/admin-keys.sh
set -uo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
ansible=$repo/.venv/bin
work=$(mktemp -d) || exit 1
trap 'cat "$work"/sshd*.pid 2>/dev/null | xargs -r kill 2>/dev/null; rm -rf "$work"' EXIT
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

for key in ansible old foreign host; do
  ssh-keygen -q -t ed25519 -N "" -C "$key" -f "$work/$key"
done
new=$(cat "$work/ansible.pub")
old=$(cat "$work/old.pub")
foreign=$(cat "$work/foreign.pub")
# A well-formed public key of a YubiKey: type, 32 bytes, application.
yubikey=$(python3 -c '
import base64, os, struct
name = b"sk-ssh-ed25519@openssh.com"
blob = b"".join(struct.pack(">I", len(x)) + x for x in (name, os.urandom(32), b"ssh:homelab"))
print(name.decode(), base64.b64encode(blob).decode(), "homelab-admin")')

printf -- '- hosts: localhost\n  connection: local\n  gather_facts: no\n  roles: [%s]\n' \
  "$repo/roles/admin-keys" >"$work/play.yml"

# A fresh home with a foreign and an old key.
setup() {
  case_name=$1
  t=$(mktemp -d "$work/case.XXXX") || exit 1
  mkdir -m 700 "$t/.ssh"
  file=$t/.ssh/authorized_keys
  printf '%s\n%s\n' "$foreign" "$old" >"$file"
  chmod 600 "$file"
  cp "$file" "$t/before"
}
role() { # <admin keys as JSON> <retired keys as JSON> [ansible options...]
  local variables="{\"admin_ssh_keys\": $1, \"admin_retired_keys\": $2}"
  shift 2
  status=0
  HOME=$t ANSIBLE_CONFIG=$repo/ansible.cfg ANSIBLE_NOCOLOR=1 "$ansible/ansible-playbook" -i localhost, \
    "$work/play.yml" -e "$variables" "$@" >"$t/log" 2>&1 || status=$?
}
both="[\"$new\", \"$yubikey\"]"
refused() { # <part of the message>
  ok "fails" test "$status" -ne 0
  ok "says why" grep -q "$1" "$t/log"
  ok "file unchanged" cmp "$file" "$t/before"
}
with_vault_key=(-e '{"ansible_ssh_private_key": "x"}')

setup "1 adds the keys"
role "$both" '[]'
ok "succeeds" test "$status" = 0
ok "foreign key still there" grep -qxF "$foreign" "$file"
ok "old key still there" grep -qxF "$old" "$file"
ok "Ansible's key" grep -qxF "$new" "$file"
ok "YubiKey with PIN required" grep -qxF "verify-required $yubikey" "$file"
ok "OpenSSH reads all four" test "$(ssh-keygen -lf "$file" | wc -l)" = 4
cp "$file" "$t/first"

case_name="2 second run"
role "$both" '[]'
ok "no change" grep -q 'changed=0 ' "$t/log"
ok "file the same" cmp "$file" "$t/first"

setup "3 symbolic link"
mkdir "$t/pve"
mv "$file" "$t/pve/authorized_keys"
ln -s "$t/pve/authorized_keys" "$file"
role "$both" "[\"$old\"]" "${with_vault_key[@]}"
ok "still a link" test -L "$file"
ok "key added to the target" grep -qxF "$new" "$t/pve/authorized_keys"
ok "old key gone from the target" no grep -qF "$old" "$t/pve/authorized_keys"

setup "4 retires the old key"
role "$both" "[\"$old\"]" "${with_vault_key[@]}"
ok "succeeds" test "$status" = 0
ok "old key gone" no grep -qF "$(cut -d' ' -f2 <<<"$old")" "$file"
ok "foreign key still there" grep -qxF "$foreign" "$file"
ok "three keys left" test "$(ssh-keygen -lf "$file" | wc -l)" = 3

setup "5 retiring while connected with an old key"
role "$both" "[\"$old\"]"
refused "key from the vault"

setup "6 no admin key"
role '[]' '[]'
refused "admin_ssh_keys"
setup "6 not a public key"
role '["hello world"]' '[]'
refused "admin_ssh_keys"
setup "6 two keys in one entry"
role "[\"$new\\n$yubikey\"]" '[]'
refused "admin_ssh_keys"
setup "6 key both wanted and retired"
role "$both" "[\"$(cut -d' ' -f1,2 <<<"$new") other-comment\"]" "${with_vault_key[@]}"
refused "both"
# Lines copied from authorized_keys: the word after the options is the type, and
# removing that would remove every key of this type.
setup "6 retired key with options"
role "$both" "[\"restrict $old\"]" "${with_vault_key[@]}"
refused "admin_retired_keys"
setup "6 retired key without the key itself"
role "$both" '["ssh-ed25519 old"]' "${with_vault_key[@]}"
refused "admin_retired_keys"

setup "7 no file yet"
rm -r "${t:?}/.ssh"
role "$both" '[]'
ok "succeeds" test "$status" = 0
ok "directory 0700" test "$(stat -c %a "$t/.ssh")" = 700
ok "file 0600" test "$(stat -c %a "$file")" = 600

# The other accounts of a machine: cloud-init puts the first key into root's file too,
# with options in front.
setup "10 retires the old key for other accounts"
mkdir -p "$t/root/.ssh" "$t/home/ubuntu/.ssh" "$t/home/clean/.ssh"
printf 'no-pty,command="echo no" %s\n%s\n' "$old" "$foreign" >"$t/root/.ssh/authorized_keys"
echo "$old" >"$t/home/ubuntu/.ssh/authorized_keys"
echo "$foreign" >"$t/home/clean/.ssh/authorized_keys"
echo "$old" >"$t/linked"
mkdir -p "$t/home/app/.ssh"
ln -s "$t/linked" "$t/home/app/.ssh/authorized_keys"
chmod 600 "$t"/root/.ssh/authorized_keys "$t"/home/*/.ssh/authorized_keys
printf -- '- hosts: localhost\n  connection: local\n  gather_facts: no\n  tasks:\n    - ansible.builtin.include_role:\n        name: %s\n        tasks_from: other-accounts\n' \
  "$repo/roles/admin-keys" >"$t/others.yml"
others() {
  status=0
  HOME=$t ANSIBLE_CONFIG=$repo/ansible.cfg ANSIBLE_NOCOLOR=1 "$ansible/ansible-playbook" -i localhost, \
    "$t/others.yml" -e "{\"admin_retired_keys\": $1, \"admin_keys_homes\": [\"$t/root\", \"$t/home\"]}" >"$t/log" 2>&1 || status=$?
}
others "[\"$old\"]"
ok "succeeds" test "$status" = 0
ok "gone for root, other key still there" test "$(cat "$t/root/.ssh/authorized_keys")" = "$foreign"
ok "gone for another account" test ! -s "$t/home/ubuntu/.ssh/authorized_keys"
ok "mode unchanged" test "$(stat -c %a "$t/root/.ssh/authorized_keys")" = 600
ok "account without the key unchanged" test "$(cat "$t/home/clean/.ssh/authorized_keys")" = "$foreign"
ok "does not follow a link" test "$(cat "$t/linked")" = "$old"
others "[\"$old\"]"
ok "second run changes nothing" grep -q 'changed=0 ' "$t/log"
others '[]'
ok "no retired key: succeeds" test "$status" = 0
ok "playbook cleans the other accounts as root" \
  grep -q 'tasks_from: other-accounts' "$repo/playbooks/admin_access/admin-keys.yml"

setup "8 login with the key from the vault"
role "$both" "[\"$old\"]" "${with_vault_key[@]}"
port=$((20000 + RANDOM % 20000))
printf '%s\n' "Port $port" "ListenAddress 127.0.0.1" "HostKey $work/host" "AuthorizedKeysFile $file" \
  "PidFile $work/sshd.pid" "StrictModes no" "UsePAM no" "PasswordAuthentication no" \
  "Subsystem sftp internal-sftp" >"$work/sshd.conf"
"$(command -v sshd || echo /usr/sbin/sshd)" -f "$work/sshd.conf" -E "$t/sshd.log"
mkdir -p "$t/inventory/group_vars/all"
echo test-only >"$t/password"
{ echo 'admin_ansible_private_key: |'; sed 's/^/  /' "$work/ansible"; } |
  "$ansible/ansible-vault" encrypt --vault-password-file "$t/password" \
    --output "$t/inventory/group_vars/all/vault.yml" >/dev/null 2>&1
rm "$work/ansible"
printf '%s\n' "[all]" "test ansible_host=127.0.0.1 ansible_port=$port" "[all:vars]" \
  "ansible_python_interpreter=/usr/bin/python3" \
  "ansible_ssh_common_args='-F none -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ControlPath=none -o IdentitiesOnly=yes -o BatchMode=yes'" \
  >"$t/inventory/hosts.ini"
ping() {
  (cd "$repo" && timeout 30 "$ansible/ansible" -i "$t/inventory/hosts.ini" test -m ping \
    --vault-password-file "$t/password")
}
ok "refused while the key is only stored" no ping
echo 'ansible_ssh_private_key: "{{ admin_ansible_private_key }}"' >"$t/inventory/group_vars/all/env.yml"
ok "works once it is switched on" ping

# Ansible keeps a connection open for a minute. A run that retires keys must not
# reuse one that was opened with the key it removes. The role writes to ~, so the
# sshd gives this login a temporary home, and that is checked first.
setup "9 retiring over a connection of the old key"
kill "$(cat "$work/sshd.pid")"
printf '#!/bin/sh\nHOME=%s exec sh -c "$SSH_ORIGINAL_COMMAND"\n' "$t" >"$t/shell"
chmod +x "$t/shell"
port=$((port + 1))
sed "s|^Port .*|Port $port|; s|^AuthorizedKeysFile .*|AuthorizedKeysFile $file|; s|^PidFile .*|PidFile $work/sshd2.pid|" \
  "$work/sshd.conf" >"$work/sshd2.conf"
echo "ForceCommand $t/shell" >>"$work/sshd2.conf"
"$(command -v sshd || echo /usr/sbin/sshd)" -f "$work/sshd2.conf" -E "$t/sshd.log"
options="-F none -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o BatchMode=yes"
printf '%s\n' "[all]" "test ansible_host=127.0.0.1 ansible_port=$port" "[all:vars]" \
  "ansible_python_interpreter=/usr/bin/python3" "ansible_ssh_common_args='$options'" >"$t/hosts.ini"
printf -- '- hosts: test\n  gather_facts: no\n  roles: [%s]\n' "$repo/roles/admin-keys" >"$t/play.yml"
ssh-keygen -q -t ed25519 -N "" -C stranger -f "$work/stranger"
python3 -c 'import json, sys; json.dump({"admin_ssh_keys": json.loads(sys.argv[1]),
  "admin_retired_keys": [sys.argv[2]], "ansible_ssh_private_key": open(sys.argv[3]).read()}, sys.stdout)' \
  "$both" "$old" "$work/stranger" >"$t/stranger.json"
run() {
  (cd "$repo" && ANSIBLE_SSH_CONTROL_PATH_DIR=$t/cp ANSIBLE_SSH_TRANSFER_METHOD=piped timeout 40 "$ansible/$@")
}
# shellcheck disable=SC2086
if [ "$(ssh $options -o ControlPath=none -i "$work/old" -p "$port" 127.0.0.1 'echo ~' 2>/dev/null)" = "$t" ]; then
  ok "the old key opens a connection" run ansible -i "$t/hosts.ini" test -m ping --private-key "$work/old"
  ok "it stays open" test -n "$(ls "$t/cp")"
  ok "a key the server does not know cannot use it" \
    no run ansible-playbook -i "$t/hosts.ini" "$t/play.yml" -e "@$t/stranger.json"
  ok "file unchanged" cmp "$file" "$t/before"
else
  failed=$((failed + 1))
  echo "FAIL $case_name: the login does not use the temporary home"
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
