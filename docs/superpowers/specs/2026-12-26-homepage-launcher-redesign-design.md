# Homepage launcher redesign: design

Approved 2026-12-26.

## Why

The homepage is mainly used as a launcher, but it looks close to stock: 8 groups
for 21 tiles, the same "for our happy home" line on every tile, and no styling.

## Goals

- The everyday apps come first and are quick to reach.
- A modern, calm look.
- Every service with a web page has a tile and a description that says what it
  is for.

## Not in this version

- Status dots and live numbers. Dots need `hostAliases` in the pod manifest,
  because the pod cannot reach the services behind its own host's nginx.
- Changes to the playbooks, the pod manifest, nginx or any firewall.
- Tiles for services without a web page: RustDesk, Dovecot, the LLM API, netcup.

## Approaches

- **A. Launcher only (chosen):** config files only, nothing new to maintain.
- **B. Plus status dots:** shows what is down, but changes the pod manifest.
- **C. Plus live numbers:** needs an API key per app, on a page without a login.

A was picked as the first step. B can follow without redoing any of it.

## Layout and tiles

Names in quotes are new, to tell the two Grafana and InfluxDB pairs apart.

**Everyday**, always open, 4 columns:

| Tile | Description |
| --- | --- |
| Nextcloud | Files, calendar and contacts |
| Immich | Photos and videos |
| Roundcube (new) | Email in the browser |
| Paperless-ngx | Scanned documents, searchable |
| Home Assistant | Lights, climate and automations |
| Jellyfin | Films, series and music |
| Vaultwarden | Password manager |
| Open WebUI | Chat with local AI models |
| BentoPDF | Edit, merge and convert PDFs |
| HyCanvas | Create designs and graphics |

**Smart Home**, collapsed at first, 4 columns:

| Tile | Description |
| --- | --- |
| "Home Grafana" | Charts of the smart home data |
| "Home InfluxDB" | Database for the sensor history |
| Zigbee2MQTT | Zigbee devices and pairing |
| EMQX | MQTT message broker |

**Admin**, collapsed at first, 4 columns:

| Tile | Description |
| --- | --- |
| Authentik | Accounts and single sign-on |
| "Server Grafana" | Server charts and alerts |
| "Server InfluxDB" | Database for the server metrics |
| Proxmox | Virtual machines and backups |
| Podman Server | Console of the container host |
| NFS Server | Console of the storage host |
| DNS Server | Console of the internal DNS host |
| FRITZ!Box | Router and internet connection |

All links stay as they are. Roundcube links to `roundcube.<internal zone>`. The
FRITZ!Box tile keeps its existing connection readout, which needs no password.

## Look

- Dark theme with the `slate` palette. This removes the light/dark switch.
- A plain dark background with a soft colour gradient replaces the Unsplash
  photo, so the page no longer loads a picture from the internet.
- Flat cards with a thin border, rounded corners and a slight lift on hover.
- Header: date, time without seconds or timezone, and the weather. The CPU,
  memory and disk readouts go, since Grafana covers them.
- Search: typing anywhere on the page opens the built-in launcher search, which
  also searches the descriptions. Phones get a button for it. There is no
  separate search box.

Built-in settings come first. `custom.css` holds only what they cannot do,
because Homepage does not document its class names and may change them.

## Files

All in `playbooks/homepage/templates/config/`: `settings.yaml.j2`,
`services.yaml.j2`, `widgets.yaml.j2` and a new `custom.css.j2`. The existing
`copy-config-to-nfs` task picks up every `*.j2` file there.

## Checking it

Render the templates and run them in a local container of the same Homepage
version (2.11.0). Check screenshots at desktop and phone width, the search, and
that all 22 tiles have the right link. Deploying stays with the operator:
`playbooks/homepage/deploy_config.yml`, tags `copy-config-to-nfs` and
`podman-kube-start`.
