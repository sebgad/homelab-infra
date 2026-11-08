# Podman User Setup Role

This role handles the setup and configuration of a user for running Podman containers.

## Responsibilities

1. **Create User**: Creates a system user if it doesn't already exist
2. **Get User ID**: Retrieves the UID from the created or existing user and stores it in `podman_user_uid` fact
3. **UUID Mapping**: Uses the requested subuid range, or detects the next available one from `/etc/subuid` and `/etc/subgid`, and configures subordinate UID/GID mappings for rootless Podman operations
4. **Linger Login**: Activates linger login to allow the user's systemd user session to persist after logout

## Variables

### Input Variables
- `podman_user`: Username for the Podman user (default: "podman")
- `podman_user_fixed_uid`, `podman_user_fixed_gid`, `podman_user_fixed_subid_start`: IDs to use instead of the next free ones (optional, see below)
- `podman_subuid_count`: Number of UIDs to allocate (default: 65536)

### Fixing the IDs

The data on NFS is owned by these numbers, so a rebuilt host has to get the same ones.
Each service's playbook hands them to the role from its own `group_vars/<service>/env.yml`:

```yaml
# playbook
- ansible.builtin.import_role:
    name: podman/user
  vars:
    podman_user: "{{ immich_user }}"
    podman_user_fixed_uid: "{{ immich_user_uid | default('') }}"
    podman_user_fixed_gid: "{{ immich_user_gid | default('') }}"
    podman_user_fixed_subid_start: "{{ immich_user_subid_start | default('') }}"
```

```yaml
# group_vars/immich/env.yml
immich_user_uid: 1003
immich_user_gid: 1003
immich_user_subid_start: 296608
```

The variables are named after the Linux user. Without them the user gets the next free
IDs, and every run prints the lines to add. An existing user whose IDs differ from the
pinned ones fails the run instead of being renumbered, and so does a range that overlaps
another user.

### Output Facts

These facts are set during role execution and can be used in subsequent tasks:

- `podman_user_uid`: The actual UID of the configured user (retrieved from /etc/passwd)
- `podman_user_gid`: The actual primary GID of the configured user
- `podman_subuid_start`: The start of the subuid and subgid range (as integer)
- `podman_subuid_end`: The ending subuid range (calculated based on start + count)

These are the names `roles/storage/zfs-nfs` and `roles/storage/nfs` assert on, so
a playbook that hands them to the NFS server should pass them through unrenamed.

## Tags

All tasks use the `podman-user-setup` tag, allowing selective execution.

## Example Usage

```yaml
- import_role:
    name: podman-user-setup
  vars:
    podman_user: "homeassistant"
    podman_user_fixed_uid: 1001
    podman_subuid_count: 65536
```

After the role executes, you can use the returned facts:

```yaml
- name: Display configured UID ranges
  debug:
    msg: |
      User UID: {{ podman_user_uid }}
      Subuid range: {{ podman_subuid_start }}-{{ podman_subuid_end }}
```

## Notes

- Requires `become: yes` for user and loginctl operations
- The role uses idempotent operations where possible
- Without a fixed start, the range goes after the highest one in `/etc/subuid` and `/etc/subgid`
- If UUID mappings already exist, they won't be re-configured
- Linger login is necessary for user services to start automatically on boot
- With no ranges in use, the first one starts at 100000

