#!/usr/bin/env bash
# Checks playbooks/podman_servers/service-user-storage.yml, which every service
# with storage imports: that the user, its IDs and the datasets reach the right
# server, for each tag. Runs it on made-up hosts, all of them this machine, with
# stand-ins for the roles that only write down what they were given. Also checks
# that storage/zfs-nfs refuses to export to nobody in particular.
#
# Then lists which servers each service playbook reaches, without running it: a
# forgotten service_hosts would create authentik's user on podman-server.
# Needs ansible.
#
#   bash tests/service-user-storage.sh
set -uo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
passed=0; total=0
check() { # <what> <expected> <got>
  total=$((total + 1))
  if [ "$2" = "$3" ]; then passed=$((passed + 1)); else
    printf 'FAILED: %s\n  expected: %s\n  got:      %s\n' "$1" "$2" "$3"
  fi
}

mkdir -p "$work"/{app/files,roles/podman/user/tasks,roles/storage/zfs-nfs/{tasks,defaults},roles/storage/nfs/tasks}
cat >"$work/hosts.ini" <<'I'
[podman_servers]
podman_server service_nfs_server=10.0.1.2 service_nfs_client=10.0.1.3
[identity_servers]
identity_server service_nfs_server=10.0.2.2 service_nfs_client=10.0.2.3
[nfs_servers]
nfs_server
[all:vars]
ansible_connection=local
ansible_become=false
ansible_python_interpreter=/usr/bin/python3
I

note() { # <words>: a task that writes them down, with the host in front
  printf -- '- name: Note\n  ansible.builtin.shell: echo "{{ inventory_hostname }} %s" >>"{{ record }}"\n  changed_when: false\n' "$1"
}
# The server decides the IDs, so that a mix-up of the two shows.
cat >"$work/roles/podman/user/tasks/main.yml" <<I
---
$(note 'user={{ podman_user }} fixed={{ podman_user_fixed_uid }}/{{ podman_user_fixed_gid }}/{{ podman_user_fixed_subid_start }}')
- name: Set the IDs
  ansible.builtin.set_fact:
    podman_user_uid: "{{ 2001 if inventory_hostname == 'identity_server' else 1001 }}"
    podman_subuid_start: "{{ 200000 if inventory_hostname == 'identity_server' else 100000 }}"
I
ids='{{ datasets | join(",") }} ids={{ podman_user_uid }}/{{ podman_subuid_start }}'
echo 'set_permissions: true' >"$work/roles/storage/zfs-nfs/defaults/main.yml"
note "zfs=$ids permissions={{ set_permissions }} for={{ nfs_allowed_hosts | join(',') }}" >"$work/roles/storage/zfs-nfs/tasks/main.yml"
note "mount=$ids from={{ nfs_default_server }}" >"$work/roles/storage/nfs/tasks/main.yml"

# Two services, as their playbooks do it. The play after the import has to find
# the files beside its own playbook, not beside the imported one.
service() { # <hosts of the service> <lines for vars>
  cat <<I
- name: User and storage
  ansible.builtin.import_playbook: $repo/playbooks/podman_servers/service-user-storage.yml
  vars:
    service_user: "{{ my_user }}"
    service_user_uid: "{{ my_user_uid | default('') }}"
    service_user_gid: "{{ my_user_gid | default('') }}"
    service_user_subid_start: "{{ my_user_subid_start | default('') }}"
    service_datasets: "{{ my_datasets }}"
$2
- name: After
  hosts: $1
  gather_facts: false
  tasks:
$(note "after={{ lookup('ansible.builtin.file', 'files/mine') }}" | sed 's/^/    /')
      tags: [after]
I
}
echo mine >"$work/app/files/mine"
service podman_servers '    set_permissions: false' >"$work/app/podman.yml"
service identity_servers '    service_hosts: identity_servers' >"$work/app/identity.yml"

run() { # <podman|identity> <tags or ""> [arguments...]: prints what was written down
  local record; record=$(mktemp "$work/record.XXXX")
  (cd "$work" && ANSIBLE_ROLES_PATH="$work/roles" ansible-playbook -i hosts.ini "app/$1.yml" ${2:+--tags "$2"} \
    -e record="$record" -e my_user=app -e '{"my_datasets": {"db": {}, "data": {}}}' "${@:3}" </dev/null >"$record.log" 2>&1) ||
    echo "exit $? $(grep -m1 -E 'fatal|ERROR' "$record.log")" >>"$record"
  paste -sd'|' "$record"
}

pinned=(-e my_user_uid=1003 -e my_user_gid=1004 -e my_user_subid_start=296608)
user='podman_server user=app fixed=1003/1004/296608'
zfs='nfs_server zfs=db,data ids=1001/100000 permissions=False for=10.0.1.3'
mount='podman_server mount=db,data ids=1001/100000 from=10.0.1.2'
after='podman_server after=mine'
run podman "" "${pinned[@]}" >"$work/full" &
run identity "" >"$work/identity" &
run podman podman-user-setup "${pinned[@]}" >"$work/user" &
run podman create-zfs-datasets "${pinned[@]}" >"$work/zfs" &
wait
run podman create-nfs-mounts "${pinned[@]}" >"$work/mounts" &
run podman deploy-app "${pinned[@]}" >"$work/deploy" &
run podman podman-kube-start "${pinned[@]}" >"$work/start" &
run podman create-zfs-datasets,create-nfs-mounts "${pinned[@]}" >"$work/storage" &
wait
check "a full run" "$user|$zfs|$mount|$after" "$(cat "$work/full")"
check "a service on identity-server, IDs not fixed yet" \
  "identity_server user=app fixed=//|nfs_server zfs=db,data ids=2001/200000 permissions=True for=10.0.2.3|identity_server mount=db,data ids=2001/200000 from=10.0.2.2|identity_server after=mine" \
  "$(cat "$work/identity")"
check "podman-user-setup" "$user" "$(cat "$work/user")"
check "create-zfs-datasets on its own" "$user|$zfs" "$(cat "$work/zfs")"
check "create-nfs-mounts on its own" "$user|$mount" "$(cat "$work/mounts")"
check "both storage tags" "$user|$zfs|$mount" "$(cat "$work/storage")"
check "deploy-app leaves the storage alone" "$user" "$(cat "$work/deploy")"
check "podman-kube-start leaves user and storage alone" "" "$(cat "$work/start")"

# ── No export without a host ─────────────────────────────────────────────────
# An export that names no host is open to everyone. The first task of the real
# role has to stop that; the rest of the role is left out here.
mkdir -p "$work/guard/roles/zfs-nfs/tasks"
cp -R "$repo/roles/storage/zfs-nfs/defaults" "$work/guard/roles/zfs-nfs/"
sed '/^# Install ZFS/,$d' "$repo/roles/storage/zfs-nfs/tasks/main.yml" >"$work/guard/roles/zfs-nfs/tasks/main.yml"
printf -- '- hosts: nfs_servers\n  gather_facts: false\n  roles: [zfs-nfs]\n' >"$work/guard/guard.yml"
guard() { # <nfs_allowed_hosts as JSON, or "">
  ansible-playbook -i "$work/hosts.ini" "$work/guard/guard.yml" -e podman_user_uid=1 -e podman_subuid_start=1 \
    ${1:+-e "{\"nfs_allowed_hosts\": $1}"} </dev/null 2>&1 | grep -oE 'Assertion failed|must be defined|ok=1 ' | head -1
}
guard '["10.0.1.3"]' >"$work/one" &
guard '[]' >"$work/empty" &
guard '' >"$work/unset" &
wait
check "zfs-nfs with a host" "ok=1 " "$(cat "$work/one")"
check "zfs-nfs with an empty list of hosts" "must be defined" "$(cat "$work/empty")"
check "zfs-nfs without hosts" "must be defined" "$(cat "$work/unset")"

# ── Which servers the service playbooks reach ────────────────────────────────
cd "$repo" || exit 1
mapfile -t services < <(grep -l 'service-user-storage.yml' playbooks/*/*.yml | grep -v podman_servers/)
check "service playbooks found" yes "$([ ${#services[@]} -ge 14 ] && echo yes || echo "${#services[@]}")"
for ((i = 0; i < ${#services[@]}; i += 5)); do
  for f in "${services[@]:i:5}"; do
    ansible-playbook -i "$work/hosts.ini" --list-hosts "$f" </dev/null 2>/dev/null |
      grep -oE '^ +[a-z]+_server$' | sort -u | xargs >"$work/$(basename "$f").hosts" &
  done
  wait
done
for f in "${services[@]}"; do
  case $(basename "$f" .yml) in authentik | netcup | vaultwarden) server=identity_server ;; *) server=podman_server ;; esac
  check "servers of $f" "$(printf '%s\n' nfs_server $server | sort | xargs)" "$(cat "$work/$(basename "$f").hosts")"
done

echo "$passed of $total passed"
[ "$passed" = "$total" ]
