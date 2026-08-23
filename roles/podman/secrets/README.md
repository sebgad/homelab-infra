# Podman Secrets Role

This role creates Kubernetes Secret objects for use with Podman and applies them using `podman kube play`.

## Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `podman_secret_name` | Name of the secret (required) | "" |
| `podman_secrets_data` | Dictionary of secret key-value pairs (required) | {} |
| `podman_secrets_temp_dir` | Temporary directory for secret YAML file | /tmp |
| `podman_secrets_namespace` | Kubernetes namespace for the secret | default |

## Example Usage

### Basic Usage

```yaml
- name: Create application secrets
  import_role:
    name: podman-secrets
  vars:
    podman_secret_name: myapp
    podman_secrets_data:
      database_password: "{{ db_password }}"
      api_key: "{{ api_key }}"
      secret_token: "{{ secret_token }}"
```

### With Custom Namespace

```yaml
- name: Create nextcloud secrets
  import_role:
    name: podman-secrets
  vars:
    podman_secret_name: nextcloud
    podman_secrets_namespace: applications
    podman_secrets_data:
      cool_password: "{{ nextcloud_env.COOL_PASSWORD | default('changeme') }}"
      database_root_password: "{{ nextcloud_env.MARIADB_ROOT_PASSWORD | default('changeme') }}"
      database_user_password: "{{ nextcloud_env.MARIADB_PASSWORD | default('changeme') }}"
      redis_password: "{{ nextcloud_env.REDIS_PASSWORD | default('changeme') }}"
```

## Role Tasks

1. **Validate required variables** - Ensures `podman_secret_name` and `podman_secrets_data` are provided
2. **Generate secret YAML file** - Creates a temporary Kubernetes Secret manifest from the template
3. **Apply secret with podman kube play** - Deploys the secret using `podman kube play`
4. **Display results** - Shows stdout/stderr output from podman command
5. **Clean up temporary file** - Removes the temporary YAML file

## Tags

All tasks use the `podman-secrets` tag for selective execution:
```bash
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/<service>/<service>.yml --tags podman-secrets
```
