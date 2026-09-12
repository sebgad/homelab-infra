# Podman User Setup Role

This role handles the setup and configuration of a user for running Podman containers.

## Responsibilities

1. **Create User**: Creates a system user if it doesn't already exist
2. **Get User ID**: Retrieves the UID from the created or existing user and stores it in `podman_user_uid` fact
3. **Dynamic UUID Mapping**: Detects the next available subuid range from `/etc/subuid` and configures subordinate UID/GID mappings for rootless Podman operations
4. **Linger Login**: Activates linger login to allow the user's systemd user session to persist after logout

## Variables

### Input Variables
- `podman_user`: Username for the Podman user (default: "podman")
- `podman_user_uid`: UID for the user (optional, will be auto-assigned if not specified)
- `podman_subuid_count`: Number of UIDs to allocate (default: 65536)

### Output Facts

These facts are set during role execution and can be used in subsequent tasks:

- `podman_user_uid`: The actual UID of the configured user (retrieved from /etc/passwd)
- `podman_subuid_start`: The starting subuid range (auto-detected from /etc/subuid, as integer)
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
    podman_user_uid: 1001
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
- Subuid range is **automatically detected** from the last entry in `/etc/subuid` to avoid conflicts
- If UUID mappings already exist, they won't be re-configured
- Linger login is necessary for user services to start automatically on boot
- If `/etc/subuid` doesn't exist, it defaults to starting at 100000

