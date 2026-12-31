# Unattended-Upgrades Role

This role configures automatic security updates on Ubuntu/Debian systems using the unattended-upgrades package.

## Variables

None required. The defaults in `defaults/main.yml` are the policy the Ubuntu
guests use:

- Security and regular updates (never `-proposed`)
- Automatic reboots when needed
- Removes unused dependencies

The server VMs set `unattended_upgrades_automatic_reboot: false`: the Proxmox host
reboots them together, see `playbooks/proxmox_servers/reboot-vms.yml`.

A host that needs less overrides them. The Proxmox host
(`playbooks/proxmox_servers/unattended-upgrades.yml`) takes Debian-Security only,
never reboots, keeps old kernels and mails root on errors.
`unattended_upgrades_replace_default_origins` is what makes "only" work there:
it clears the origins of the package's `50unattended-upgrades`, which on Debian
include point releases.

## Tasks

- Writes `/etc/apt/apt.conf.d/52unattended-upgrades-local` from the variables
- Ensures the package is installed, and the service running and enabled
- Sets the timezone to Europe/Berlin

Every task carries the `unattended-upgrades` tag, so the role can be applied
without the rest of the `setup-system.yml` playbook that includes it — those
also run `apt dist-upgrade` and reboot.
