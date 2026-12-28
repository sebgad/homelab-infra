# Podman Secrets Role

This role creates Kubernetes Secret objects for use with Podman and applies them using `podman kube play`.

## Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `podman_secret_name` | Name of the secret (required) | none |
| `podman_secret_data` | Dictionary of secret key-value pairs (required) | none |

## Example Usage

### Basic Usage

```yaml
- name: Create application secrets
  import_role:
    name: podman/secrets
  vars:
    podman_secret_name: myapp
    podman_secret_data:
      database_password: "{{ db_password }}"
      api_key: "{{ api_key }}"
      secret_token: "{{ secret_token }}"
```

## Role Tasks

1. **Validate required variables** - Ensures `podman_secret_name` and `podman_secret_data` are provided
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
