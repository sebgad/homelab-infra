# Unattended-Upgrades Role

This role configures automatic security updates on Ubuntu/Debian systems using the unattended-upgrades package.

## Variables

None required. All defaults are provided.

## Tasks

- Configures unattended-upgrades with security and regular updates (never `-proposed`)
- Enables automatic reboots when needed
- Removes unused dependencies
- Ensures the service is running and enabled

Every task carries the `unattended-upgrades` tag, so the role can be applied
without the rest of the `setup-system.yml` playbook that includes it — those
also run `apt dist-upgrade` and reboot.
