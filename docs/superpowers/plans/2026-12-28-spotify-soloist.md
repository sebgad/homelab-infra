# Spotify Soloist Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** audio-zhu plays Spotify through Soloist instead of librespot, with AirPlay unchanged and a one-variable way back.

**Architecture:** Soloist plays into a system-wide PipeWire whose only sink is the existing dmix device `shared_dac`. A script installs new Soloist builds before the 90-day expiry. The Pi's own settings (config.txt, Wi-Fi) move out of the librespot role, so that role can be deleted later.

**Tech Stack:** Ansible, systemd 257, PipeWire 1.4.2, WirePlumber 0.5.8, Bash, Debian 13 on a Raspberry Pi 3B.

**Spec:** [../specs/2026-12-28-spotify-soloist-design.md](../specs/2026-12-28-spotify-soloist-design.md)

## Global Constraints

- **Claude never runs `ansible-playbook` (except `--syntax-check`), never changes the Pi, and never reads the vault or the saved key.** Steps marked **Operator** are the user's; commands for them are in fish syntax.
- `inventories/` is its own private git repository. `group_vars/spotify/vault.yml` has an uncommitted change by the user: never stage it.
- The key variable is `spotify_soloist_api_key`. Every task that touches it has `no_log: true`.
- Do not change the blockinfile marker `ANSIBLE MANAGED BLOCK: librespot`. A new marker would add a second block to config.txt and reboot the Pi.
- Check each task with `uv run ansible-lint <changed files>` (0 failures) and `uv run ansible-playbook --syntax-check -i inventories/production/hosts.ini playbooks/spotify/spotify.yml`. No apostrophes in free-form `shell` tasks.

## Review Focus

| Condition | Expected | Pinned in |
| --- | --- | --- |
| Pi was off for more than 90 days, so the installed build has expired | plays again a few minutes after boot, no manual step | Task 2, case 6 |
| Download is truncated, an error page, or does not run | installed build stays, update unit fails visibly | Task 2, cases 4 and 5 |
| New build arrives while music plays | music continues, restart follows on a later run | Task 2, case 3 |
| DAC is powered on after the Pi | sound works without a restart by hand | Task 5, step 4 |
| Somebody else in the family selects audiozhu | known and documented behaviour | Task 5, step 5 |

---

### Task 1: Move the Pi's own settings into their own role

**Files:**
- Create: `roles/audio/raspberry-pi/{defaults,tasks,handlers}/main.yml`, `roles/audio/raspberry-pi/templates/wifi-powersave.conf.j2`, `roles/audio/raspberry-pi/README.md`
- Modify: `roles/audio/librespot/{defaults,tasks,handlers}/main.yml`, `roles/audio/librespot/README.md`, `playbooks/spotify/spotify.yml`
- Delete: `roles/audio/librespot/templates/wifi-powersave.conf.j2`

**Interfaces:**
- Produces: role `audio/raspberry-pi` with `rpi_boot_config_path`, `rpi_dtoverlay`, `rpi_disable_onboard_audio`, `rpi_disable_bluetooth`, `rpi_disable_wifi`, `rpi_allow_reboot`, `rpi_wifi_power_save`, `rpi_wifi_interface`. Defaults and tags (`boot-config`, `wifi`) are those of the `librespot_*` originals.

- [ ] **Step 1:** Move the sections "Raspberry Pi boot configuration" and "Wi-Fi power saving" with their defaults, handlers and comments. Move the avahi block too, as `rpi_manage_avahi` with the tags `soloist`, `librespot` and `airplay`: AirPlay needs it whichever player is active.
- [ ] **Step 2:** In the playbook, run `audio/raspberry-pi` before `audio/librespot` and pass it the existing `spotify_*` variables.
- [ ] **Step 3:** Run lint and syntax check. Then `git diff -M --stat` and `grep -rn "librespot_\(dtoverlay\|disable_\(onboard\|bluetooth\|wifi\)\|wifi_\|boot_config\|allow_reboot\|manage_avahi\)" roles playbooks`. Expected: no matches.
- [ ] **Step 4:** Commit: `Move the Raspberry Pi settings out of the librespot role`.

### Task 2: The updater

**Files:**
- Create: `roles/audio/soloist/files/soloist-update.sh`
- Test: `tests/soloist-update.sh`

**Interfaces:**
- Produces: `soloist-update.sh`, no arguments, run as root. Exit 0 when the installed build is current or was replaced, 1 otherwise. Settings by environment, defaults in brackets: `SOLOIST_URL` (`https://soloist-builds.spotifycdn.com/soloist_release_arm64.tar.gz`), `SOLOIST_PROTO` (`=https`, for curl `--proto` and `--proto-redir`), `SOLOIST_BIN` (`/usr/local/bin/soloist`), `SOLOIST_STATE` (`/var/lib/soloist-update`, holds `etag`), `SOLOIST_DATA` (`/var/lib/soloist`), `SOLOIST_PENDING` (`/run/soloist-restart-pending`), `SOLOIST_RUN` (`runuser -u soloist --`, may be empty).

- [ ] **Step 1: Write the test.** `tests/soloist-update.sh` in the style of `tests/cert-install.sh`: a temporary directory, a local `python3 -m http.server`, stub `soloist` scripts that print `soloist 2.1.1.16 build <epoch> (<date>) (gabc) (linux/arm64)` and answer `ctl now --json` with `{"status": "<playing|idle>"}`, and a stub `systemctl` in `PATH` that logs its calls. It needs no root and finishes in under 20 seconds. Cases:

| # | Situation | Expected |
| --- | --- | --- |
| 1 | nothing installed, unit not enabled | binary installed mode 0755, exit 0, no restart |
| 2 | newer build, idle | installed, one `restart soloist.service`, no pending file |
| 3 | newer build, playing; then a second run while idle | first run installs without restart and leaves the pending file; second run restarts and removes it |
| 4 | truncated archive, and separately a 404 | exit 1, installed binary unchanged, no saved ETag |
| 5 | new build exits 1 on `--version`, and separately an older build time | exit 1 and exit 0, installed binary unchanged in both |
| 6 | same build, but the unit is in state `failed` | one restart |
| 7 | same ETag, unit running | exit 0, no download (server log shows only `HEAD`), no restart |

- [ ] **Step 2:** Run `bash tests/soloist-update.sh`. Expected: fails, script missing.
- [ ] **Step 3: Write the script.** `set -euo pipefail`. Order:
  1. `HEAD` for the ETag. If it equals the saved one and the binary exists, skip to 5. Spotify ignores `If-None-Match`, so the comparison has to be ours.
  2. Download into a `mktemp -d` beside `SOLOIST_BIN` (same filesystem), extract only the member `soloist` with `--no-same-owner`, mode 0755.
  3. Run its `--version` through `SOLOIST_RUN` and read the number after `build`. No number: exit 1. Not newer than the installed one: save the ETag, skip to 5.
  4. `mv` it over `SOLOIST_BIN`, save the ETag, create the pending file.
  5. Only if `systemctl is-enabled --quiet soloist.service`: restart when the unit is `failed`, or when the pending file exists and `soloist ctl now --json -D "$SOLOIST_DATA"` does not report `playing`. A failing `ctl` counts as not playing. Remove the pending file after the restart.
- [ ] **Step 4:** Run the test and `shellcheck` if installed. Expected: `7 of 7 cases passed`.
- [ ] **Step 5:** Commit: `Add an updater for Soloist builds`.

### Task 3: The soloist role

**Files:**
- Create: `roles/audio/soloist/{defaults,tasks,handlers}/main.yml`, `roles/audio/soloist/README.md`, `roles/audio/soloist/templates/{shared-dac.conf,soloist.service,soloist-pipewire.service}.j2`, `roles/audio/soloist/files/{wireplumber.conf,soloist-wireplumber.service,soloist-update.service,soloist-update.timer}`

**Interfaces:**
- Consumes: `soloist-update.sh` from Task 2.
- Produces: role `audio/soloist`, every task tagged `soloist`, with `soloist_device_name` (`inventory_hostname`), `soloist_api_key` (no default), `soloist_alsa_device` (no default), `soloist_initial_volume` (`50`), `soloist_volume_normalization` (`normal`; Soloist's own values `off|quiet|normal|loud|auto`), `soloist_cache_mb` (`100`).

- [ ] **Step 1: Packages and user.** Install `pipewire`, `pipewire-bin`, `wireplumber`, `libatomic1`, `alsa-utils`, `curl` with `install_recommends: false`. Before that, mask `pipewire.socket`, `pipewire.service` and `wireplumber.service` with `systemd` `scope: global`, so an SSH login never starts its own copy. Create system user `soloist`, home `/var/lib/soloist`, supplementary group `audio`, no login shell; the home is mode 0700.
- [ ] **Step 2: Sound configuration.** Both files were tested in this form; keep the values.

`/etc/pipewire/pipewire.conf.d/10-shared-dac.conf`:

```
context.properties = { default.clock.rate = 44100 }
context.objects = [
  { factory = adapter
    args = {
      factory.name = api.alsa.pcm.sink
      node.name = "shared_dac"
      node.description = "DAC shared with AirPlay"
      media.class = "Audio/Sink"
      api.alsa.path = "{{ soloist_alsa_device }}"
      api.alsa.disable-tsched = true
      audio.format = "S16LE"
      audio.rate = 44100
      audio.channels = 2
      audio.position = [ FL FR ]
    }
  }
]
```

`/etc/wireplumber/wireplumber.conf.d/10-soloist.conf`:

```
wireplumber.profiles = {
  soloist = {
    inherits = [ main-embedded ]
    hardware.audio = disabled
    hardware.bluetooth = disabled
    hardware.video-capture = disabled
  }
}
```

- [ ] **Step 3: Units.** All run as `User=soloist` with `NoNewPrivileges=yes`, `ProtectSystem=strict`, `ProtectHome=yes`, `PrivateTmp=yes`, `WantedBy=multi-user.target`, `StartLimitIntervalSec=0`, `RestartSec=5` and `Environment=XDG_RUNTIME_DIR=/run/soloist-audio HOME=/var/lib/soloist`.

| Unit | Settings that matter |
| --- | --- |
| `soloist-pipewire` | `ExecStart=/usr/bin/pipewire`; `SupplementaryGroups=audio`; `RuntimeDirectory=soloist-audio`, mode 0700, `RuntimeDirectoryPreserve=restart`; `Restart=always` (it exits while the DAC is missing); `LimitRTPRIO=95`, `LimitNICE=-11`, `LimitMEMLOCK=64M`; `TimeoutStartSec=15`; first `ExecStartPost` waits until the socket `pipewire-0` exists, second is `+/usr/bin/systemctl --no-block try-restart soloist-wireplumber.service soloist.service` |
| `soloist-wireplumber` | `ExecStart=/usr/bin/wireplumber -p soloist`; `Wants=` and `After=soloist-pipewire.service`; `Restart=always` |
| `soloist` | `ExecStart=/usr/local/bin/soloist -n "<name>" -i <volume> --volume-normalization <mode> -C /run/soloist/cache -z <MB> --ws 127.0.0.1:0`; `StateDirectory=soloist` and `RuntimeDirectory=soloist`, both mode 0700; `Wants=network-online.target soloist-wireplumber.service`, `After=` those and `avahi-daemon.service`; `Restart=on-failure`, `RestartPreventExitStatus=10` (expired build: the updater restarts it) |
| `soloist-update` | `Type=oneshot`, root, `ExecStart=/usr/local/sbin/soloist-update.sh`, `StateDirectory=soloist-update`, `After=network-online.target`; not enabled itself |
| `soloist-update.timer` | `OnBootSec=2min`, `OnCalendar=*-*-* 05:00`, `RandomizedDelaySec=10min`; enabled |

- [ ] **Step 4: Binary and key.** Run `soloist-update.sh` directly when the binary is missing. The key is stored only when it changed: keep its SHA-256 in `/var/lib/soloist/.api-key.sha256` (root, 0600) and compare. On a change, stop `soloist.service`, run `runuser -u soloist -- /usr/local/bin/soloist setup-api-key -D /var/lib/soloist` with the key as `stdin`, write the hash, notify the restart. First assert that `soloist_api_key` is non-empty; the message names `spotify_soloist_api_key` and `group_vars/spotify/vault.yml`, not the value.
- [ ] **Step 5: Handlers.** `Restart soloist-pipewire` (its units and both configuration files) and `Restart soloist`, with `daemon_reload`.
- [ ] **Step 6:** Lint, syntax check, and `systemd-analyze verify` on the rendered units. Expected: no complaint except executables that do not exist on this machine.
- [ ] **Step 7:** Commit: `Add a role for Spotify Soloist`.

### Task 4: Switch the playbook over

**Files:**
- Modify: `playbooks/spotify/spotify.yml`, `playbooks/spotify/templates/{asound.conf,shairport-sync.conf}.j2` (comments only), `docs/spotify-relay.md`, `README.md`, `scripts/rpi-install-lite.sh` (comments at lines 25 and 131)
- Modify, inventory repository: `inventories/production/group_vars/spotify/env.yml`

**Interfaces:**
- Consumes: the roles from Tasks 1 and 3.
- Produces: `spotify_player`, `soloist` (default) or `librespot`.

- [ ] **Step 1:** In `pre_tasks`, assert the value of `spotify_player`, then stop and disable the service of the other player if it is installed (`raspotify`, or `soloist` with `soloist-update.timer`). Tags `soloist` and `librespot`. Both players use the same device name, so they must never run together.
- [ ] **Step 2:** Give both player roles a `when` on `spotify_player`. Pass `soloist_alsa_device` the same expression `librespot_alsa_device` uses. `spotify_volume_normalisation` maps to `normal` or `off`. Add the tag `soloist` to the asound.conf block.
- [ ] **Step 3:** `verify` checks the unit of the selected player; for Soloist it also prints `soloist ctl status -D /var/lib/soloist`.
- [ ] **Step 4:** In `env.yml`, add `spotify_player: soloist` and mark the settings only librespot reads: `spotify_bitrate`, `spotify_mixer_type`, `spotify_autoplay`, `spotify_extra_env`.
- [ ] **Step 5:** Rewrite the librespot parts of `docs/spotify-relay.md`: how to get the key, pairing, updates and expiry, checking (`journalctl -u soloist`, `systemctl list-timers soloist-update.timer`), going back to librespot. The table of contents in `README.md` keeps its row.
- [ ] **Step 6:** Lint and syntax check. Commit in both repositories, in the inventory only `env.yml`: `Play Spotify through Soloist on audio-zhu`.

### Task 5: Deploy and test on the Pi

- [ ] **Step 1 (Operator):** turn on the Pi and the DAC, then:

```fish
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/spotify/spotify.yml --tags soloist,verify --ask-vault-password
```

- [ ] **Step 2 (Claude, read-only over SSH):** the three units are active, `raspotify` is inactive, the update timer is scheduled, `journalctl -u soloist` shows no discovery warning, and `avahi-browse -rtp _spotify-connect._tcp` on the desktop lists the Pi.
- [ ] **Step 3 (Operator):** select audiozhu in the Spotify app and play for ten minutes. Claude checks the log for errors and that the DAC runs at 44100 Hz.
- [ ] **Step 4 (Operator):** five short tests, Claude reads the logs after each:
  - Start AirPlay while Spotify plays, then the other way round. Both are heard.
  - Reboot the Pi. audiozhu is back and plays without pairing again.
  - Switch the DAC off, reboot the Pi, switch the DAC on. Sound works within a minute.
  - Switch the DAC off and on while music plays, then press play. The runbook says sound returns by itself; correct it if not.
  - `sudo systemctl kill -s KILL soloist-pipewire`, wait 15 seconds, press play. Sound works.
- [ ] **Step 5 (Operator):** somebody else in the family selects audiozhu from their own account. Then select it again from yours. Record in `docs/spotify-relay.md` whether it played and whether you had to pair again.
- [ ] **Step 6:** commit the documentation.

**Going back:** set `spotify_player: librespot`, run the same playbook with `--tags soloist,librespot,verify`.

### Task 6: Remove librespot (from 2027-01-11, if Soloist has been reliable)

- [ ] **Step 1:** Delete `roles/audio/librespot`, `spotify_player` and the librespot-only settings. Add a task that purges `raspotify` and removes `/etc/apt/sources.list.d/raspotify.list` and `/usr/share/keyrings/raspotify_key.asc`.
- [ ] **Step 2:** `git grep -n librespot`. Expected: only the config.txt marker with a comment on why it keeps its name, and the history in `docs/`.
- [ ] **Step 3:** Lint, syntax check, commit. **Operator** deploys with `--tags soloist,verify`.
