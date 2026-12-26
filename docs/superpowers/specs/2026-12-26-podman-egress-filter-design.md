# Egress filter for the podman service users: design

Approved 2026-12-26.

## Why

Pods could open connections to SSH and Cockpit on their host, the NFS server,
the router and the rest of the LAN. UFW filters incoming traffic only. The NFS
exports trust the podman server's address, so a process that escapes a container
could probably read the data of every service, not only its own.

## Goals

- A compromised service reaches the internet and what it needs, nothing else.
- New services are covered without anyone thinking of it.
- The filter fails visibly (connection refused), not with timeouts.

## Not in this version

- Limits on internet access.
- A log of blocked connections, or a log-only phase before enforcing. Decided
  against; the ruleset only counts what it rejects.
- Protection against root on the host, or against `podman-server`, which has sudo.

## What service users may reach

| Destination | Rule |
| --- | --- |
| Internet, DNS on the host's resolver, replies to incoming connections | allowed |
| The host itself, loopback included | 443 (nginx); Roundcube also 143, Nextcloud also 993 |
| Storage network, LAN, every other private address, multicast | rejected |
| LAN from Home Assistant | allowed, except our own servers and the desktop |
| Desktop port 11434 (LLM) from Paperless | allowed |

Home Assistant gets the LAN rather than a device list, so adding a device needs no
playbook run.

## Approaches

- **A. Own nftables table, matched on the sending user (chosen).** Rootless pod
  traffic leaves the host from pasta's sockets, which belong to the service user.
  Kernel NFS traffic does not, so the mounts are unaffected. It also covers
  processes that escaped a container.
- **B. The same matches in UFW's raw rule files.** Works too, but a mistake there
  takes the whole firewall down with it.
- **C. Network settings per pod.** Touches every app and does not cover an escape.

## How it is built

- `playbooks/podman_servers/egress-filter.yml`, tag `egress-filter`. Settings are the
  `podman_egress_*` variables in `group_vars/podman_servers/env.yml`.
- Matches UIDs 1001-59999 (service users) and 100000 and up (their subordinate IDs),
  not a list of users.
- Its own systemd unit, `podman-egress-filter.service`, loads one table before the
  network comes up. Ubuntu's `nftables.service` stays disabled: it flushes the whole
  ruleset, UFW's included.
- The playbook tests the result as a service user and takes the filter down again if
  the test fails.

## Known limits

- Connections that are open when the filter first loads stay open until they close.
- The host has no global IPv6 address today. If it gets one, the LAN's global prefix
  has to be added to the rejected ranges.
