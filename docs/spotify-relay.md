# Spotify Connect on a Raspberry Pi

A Pi that appears in everyone's Spotify app as a playback target. Selecting it
hands the stream over: Spotify's servers talk to the Pi directly, so the phone
that started the music can walk out of the building without stopping it.

- Playbook: [playbooks/spotify/spotify.yml](../playbooks/spotify/spotify.yml)
- Roles: [raspberry-pi](../roles/audio/raspberry-pi/README.md) for the hardware,
  [soloist](../roles/audio/soloist/README.md) for the player
- Install script: [scripts/rpi-install-lite.sh](../scripts/rpi-install-lite.sh)
- Runs on: a Raspberry Pi 3B, bare metal

The player is Soloist, Spotify's own headless Connect player. It needs an API key
from an account with **Spotify Premium**. Until December 2026 it was librespot,
which Spotify no longer gives the keys to decrypt music: the Pi still shows up and
accepts playback, but skips every track (`error audio key 0 1` in its log).

## Why this one is not a container

Everything else here is a rootless Podman pod behind nginx. This is not, on
purpose. Connect discovery is mDNS on the host network and playback needs
`/dev/snd`, so a container would need host networking and the sound device
passed through — which is the whole machine, minus the convenience. There is no
persistent state worth putting on ZFS either: the Spotify login is replaced by
pairing again.

So it is one bare-metal playbook against its own inventory group, and the only
shared role it uses is `unattended-upgrades`.

## The hardware

The Pi 3B is a good fit — decoding 320 kbps Vorbis is nothing for an A53, and
the box otherwise idles. Two things do matter:

**Do not use the 3.5 mm jack.** On a 3B it is PWM-driven off the SoC, roughly
11 effective bits, with an audible noise floor. It undoes everything else.

| Output | Notes |
|---|---|
| **I²S DAC HAT** | PCM5102 board (~15 €) or HiFiBerry DAC+. Best result, bypasses USB. Needs `spotify_dtoverlay` |
| **USB DAC** | Also fine, and shares the USB 2.0 bus with the NIC — nowhere near saturating it. Needs no overlay |

**Prefer wired ethernet.** 2.4 GHz-only WLAN carries 320 kbps easily, but it is
what will cause dropouts in a congested building. On wireless, the playbook also
turns the radio's power saving off (`spotify_wifi_power_save`) — see
[the role's note](../roles/audio/raspberry-pi/README.md#wi-fi-power-saving) for why
that is an audio setting and not a power one.

## 1. Write the card

`rpi-install-lite.sh` downloads the current Raspberry Pi OS Lite (64-bit),
verifies it against the published SHA-256, writes it, and leaves a first-boot
script on the boot partition that sets the hostname, renames the stock user,
installs the SSH keys, turns password authentication off and reboots. No monitor,
no keyboard, no wizard.

```fish
./scripts/rpi-install-lite.sh --list

sudo ./scripts/rpi-install-lite.sh \
  --device /dev/sdX \
  --hostname spotify \
  --user pi \
  --ssh-key /tmp/admin-keys.pub
```

The key file holds both admin keys, see [A new machine](admin-access.md#a-new-machine).

It asks for a console password (press Enter for key-only login) and then for
the device path, spelled out, before it destroys anything. `--dry-run` resolves
and verifies the image and prints the plan without writing.

For a Pi on WLAN, add `--wifi-ssid`/`--wifi-psk`. Everything about audio is
left alone here deliberately — a flashing script runs once, and `config.txt`
belongs to the playbook, which can be re-run.

First boot resizes the filesystem, applies the settings and reboots itself;
give it two or three minutes, then:

```fish
ssh pi@spotify.local
```

An SD card is the usual failure mode for an always-on Pi. A 3B+ boots from a
USB SSD out of the box; a plain 3B needs the USB-boot OTP bit set once
(`program_usb_boot_mode=1` in `config.txt`, boot, then remove the line).

## 2. Inventory

`inventories/production/hosts.ini`:

```ini
[spotify]
audio_zhu ansible_host=audio-zhu.int.sebastianyue.de ansible_user=audiozhu
```

The Python interpreter and the SSH options come from `[all:vars]`, the key from the vault.
Run `playbooks/admin_access/admin-keys.yml` with `--limit audio_zhu` first.

Name the host something other than `spotify`, or Ansible warns that a group and
a host share a name.

No `:children` block: this group is the Pi itself, not a service composed from
the podman and NFS servers.

`inventories/production/group_vars/spotify/env.yml` — as deployed, with a
TempoTec HiFier Serenade on USB:

```yaml
---
# What it is called in the Spotify app.
spotify_device_name: Wohnzimmer

# From `aplay -L` on the Pi; the playbook prints the candidates when this is
# unset. Empty means "the ALSA default", which is only right with one card.
spotify_alsa_device: "hw:CARD=USB,DEV=0"

spotify_initial_volume: 45
spotify_volume_normalisation: true

# No dtoverlay: that is only for an I2S HAT. The onboard chip still goes off,
# so the USB card is the only one and its name stops moving between boots.
spotify_disable_onboard_audio: true
spotify_disable_bluetooth: true
```

For an **I²S DAC HAT** instead, add `spotify_dtoverlay: hifiberry-dac` and point
`spotify_alsa_device` at `hw:CARD=sndrpihifiberry,DEV=0`.

The vault holds two secrets: the Soloist API key (next section) and the MQTT broker
password (below). The settings are listed in the
[soloist](../roles/audio/soloist/README.md) and
[raspberry-pi](../roles/audio/raspberry-pi/README.md) roles;
[the playbook](../playbooks/spotify/spotify.yml) shows which `spotify_*` variable sets which.

## 3. The API key

Create it at [developer.spotify.com/dashboard/soloist](https://developer.spotify.com/dashboard/soloist)
with a Premium account. If the page refuses, log out and in again, or create any app in
the [dashboard](https://developer.spotify.com/dashboard) first. Then:

```fish
ansible-vault edit inventories/production/group_vars/spotify/vault.yml
```

```yaml
spotify_soloist_api_key: "..."
```

To replace the key, change it there and deploy with `--tags soloist`.

## 4. Deploy

```bash
ansible-playbook -i inventories/production/hosts.ini playbooks/spotify/spotify.yml
```

…or ▶ on the playbook card in the **Playbook Runner** dashboard.

The DAC has to be switched on. Without it PipeWire does not start and the playbook stops
halfway; run it again once the DAC is on.

On a new Pi the name of the DAC is not known yet, so start with the hardware alone:

```bash
ansible-playbook -i inventories/production/hosts.ini playbooks/spotify/spotify.yml --tags boot-config
```

This reboots the Pi, because `config.txt` is read by the firmware (`spotify_allow_reboot:
false` only tells you to). Then `aplay -L` on the Pi lists the devices. Put the `hw:` name in
`spotify_alsa_device` and run the whole playbook.

Tags: `boot-config` for `config.txt` and the overlay, `soloist` for the player,
PipeWire and the shared DAC, `airplay` for shairport-sync and the shared DAC
(below), `wifi` for the radio's power saving, `base` for unattended-upgrades,
`verify` for the final status check.

## 5. Pair it

Open Spotify on a phone in the same network and pick the Pi from the device list. That
logs Soloist in, and it stays logged in across restarts. It holds one login at a time.

To start over, for example with another account:

```bash
sudo systemctl stop soloist
sudo runuser -u soloist -- soloist -n audiozhu --pair -D /var/lib/soloist   # now pick it in the app
sudo systemctl start soloist
```

## Updates

Every Soloist build stops working 90 days after its build date. `soloist-update.timer`
looks for a new one 2 minutes after boot and at 05:00, and restarts the player only when no
music plays. A failed attempt is repeated every 2 minutes, up to five times. After a long time switched off, the Pi therefore needs a few minutes before it
shows up in Spotify.

```bash
systemctl list-timers soloist-update.timer
journalctl -u soloist-update              # which build was installed, and when it expires
sudo systemctl start soloist-update       # look now
```

## Going back to librespot

Set `spotify_player: librespot` in `group_vars/spotify/env.yml` and deploy with
`--tags soloist,librespot,verify`. This stops Soloist and starts raspotify, which stays
installed. It only helps if Spotify accepts librespot again. For the way back to Soloist, `--tags
soloist,verify` is enough.

## Verifying

On the Pi:

```bash
systemctl status soloist soloist-pipewire soloist-wireplumber
journalctl -u soloist -f            # follow while you select it in the app
sudo runuser -u soloist -- soloist ctl status -D /var/lib/soloist
aplay -L                            # the device strings
speaker-test -D shared_dac -c 2     # is the DAC wired up
```

The endpoint should appear in Spotify's device list within seconds of the
service starting.

## When it does not appear

Discovery is mDNS, so the causes are, in order of likelihood:

1. **The phone is on a different VLAN or the guest network.** mDNS does not
   cross subnets without a reflector.
2. **avahi-daemon is not running.** The role installs and enables it; check
   `systemctl status avahi-daemon`.
3. **Soloist is not running.** `journalctl -u soloist` says why: a missing API key, or
   exit code 10 for an expired build. For the latter see [Updates](#updates).

Playback that stutters on WLAN is the radio, not the Pi - move it to ethernet
before changing anything else.

It appears and plays, but there is no sound: look at `journalctl -u soloist-pipewire`.
While the DAC is switched off, PipeWire is started again every 5 seconds and sound returns
by itself soon after the DAC is back.

## Clicks during playback

While music plays, watch the `ERR` column of the line `shared_dac`:

```bash
sudo runuser -u soloist -- env XDG_RUNTIME_DIR=/run/soloist-audio pw-top
```

Each count is a buffer that ran dry, and usually one audible click.

| What you see | Where to look |
|---|---|
| Errors at every track change | the network - a fresh fetch at each one |
| Errors all through a track | the Pi: `vcgencmd get_throttled`, then the USB path below |
| No errors, but audible clicks | the USB controller, the DAC's own clock, or interference |

For the network, `iw dev wlan0 link` shows the signal and `iw dev wlan0 get power_save` the
power saving.

A strong signal with collapsed throughput means latency, not bandwidth: that is
power saving, and `spotify_wifi_power_save: false` (the default) is what turns
it off.

Clicks with **no** error counted are a different fault. On a Pi the usual cause is the `dwc_otg` USB controller running
out of headroom for isochronous transfers — `snd_usb_audio`'s `lowlatency=Y`
default queues fewer URBs than that controller reliably survives. Check with:

```bash
cat /sys/module/snd_usb_audio/parameters/lowlatency
```

`snd_usb_audio.lowlatency=0` in `cmdline.txt` restores the deeper queue. The
onboard 3.5 mm jack and a bus-powered DAC sharing the Pi's supply are the other
two candidates; `vcgencmd get_throttled` should read `0x0`.

## Shutting it down from Home Assistant

`playbooks/spotify/spotify.yml` has a second play that installs a small MQTT
service on the Pi. It publishes a Home Assistant **discovery** config, so the
button creates itself - nothing goes into `configuration.yaml`.

| | |
|---|---|
| Broker | the EMQX in the homeassistant pod, the one podman-monitor already publishes to |
| Discovery topic | `homeassistant/button/spotify_relay/shutdown/config`, retained |
| Command topic | `spotify/shutdown`, payload `shutdown` |
| Availability | `spotify/availability`, retained, and set as the MQTT last will |

The availability topic is the part worth having: the button goes *unavailable*
in Home Assistant once the machine is actually off, instead of sitting there
looking pressable.

### The password

It goes in the vault, next to the API key - never `env.yml`:

```fish
ansible-vault edit inventories/production/group_vars/spotify/vault.yml
```

```yaml
spotify_mqtt_password: "..."
```

In the **Playbook Runner** dashboard the service offers **Create vault** while no
`vault.yml` exists. The playbook asserts the variable is set before it deploys
anything, so a missing vault fails loudly rather than installing a service that
cannot log in.

### Deploying and testing

```bash
ansible-playbook -i inventories/production/hosts.ini playbooks/spotify/spotify.yml --tags mqtt
```

Then, without involving Home Assistant at all:

```bash
systemctl status spotify-mqtt-control        # on the Pi
journalctl -u spotify-mqtt-control -f

# from anywhere on the LAN - this really does shut the Pi down
mosquitto_pub -h homeassistant-emqx.int.sebastianyue.de -u smart_plugs -P '...' \
  -t spotify/shutdown -m shutdown
```

### Why it cannot be talked into anything else

Two properties, both deliberate:

- **The command never travels over MQTT.** A press only selects a row in
  `spotify_mqtt_actions`; the command comes from that table on the Pi. A broker
  publishing `{"cmd": "rm -rf /"}` on the command topic gets ignored.
- **Retained messages on a command topic are ignored.** Home Assistant does not
  retain button presses, and a stray retained `shutdown` would otherwise fire on
  every connect - meaning every boot, for a machine that would then never stay
  up.

Adding a reboot button is one entry in `spotify_mqtt_actions`:

```yaml
  reboot:
    name: Reboot
    payload: reboot
    icon: "mdi:restart"
    command: ["/usr/bin/systemctl", "reboot"]
```

## AirPlay

With `spotify_airplay_enabled: true` the same Pi is also an AirPlay speaker,
for iPhones, Macs and the Linux desktop. It is shairport-sync from Debian's own
archive, which is built without AirPlay 2: a classic AirPlay receiver, so it
plays from one source at a time and cannot join an AirPlay 2 multi-room group.

```yaml
spotify_airplay_enabled: true
# spotify_airplay_name: audiozhu         # defaults to spotify_device_name
spotify_airplay_allow_interruption: true  # a new sender takes over
```

### One DAC, two players

The DAC opens for one process at a time, so Soloist and shairport-sync cannot both hold
`hw:CARD=USB,DEV=0`. With AirPlay on, the playbook writes `/etc/asound.conf` with a dmix PCM,
`shared_dac`, over `spotify_alsa_device`. shairport-sync plays into it directly, Soloist
through its own PipeWire. `spotify_alsa_device` keeps meaning the hardware.

The dmix slave runs at 44.1 kHz/16 bit with a 500 ms buffer. That is also the limit for
Spotify's lossless quality here. If Spotify and AirPlay play at once, you hear both mixed;
stop one.

The players run as different users, which is why the dmix IPC is keyed without the uid and
mode `0666`.

### Deploying

```fish
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/spotify/spotify.yml --tags boot-config,soloist,airplay,verify
```

### On the Linux desktop

PipeWire finds AirPlay receivers itself once its RAOP discovery module is
loaded, and lists each as an ordinary output device. On Arch/CachyOS the module
is in a separate package:

```fish
sudo pacman -S pipewire-zeroconf
mkdir -p ~/.config/pipewire/pipewire.conf.d
printf '%s\n' 'context.modules = [' \
  '  { name = libpipewire-module-raop-discover args = { } }' \
  ']' > ~/.config/pipewire/pipewire.conf.d/raop-discover.conf
systemctl --user restart pipewire pipewire-pulse wireplumber
```

The Pi then shows up as a sink (`wpctl status`, or the desktop's sound
settings). Discovery needs `avahi-daemon` running on the desktop.

If it appears but plays nothing, or drops out, suspect the desktop's firewall.
AirPlay 1 has the receiver send timing requests back to the sender over UDP,
to ports PipeWire picks at random, and a default-deny ufw drops them:

```fish
sudo ufw allow from 192.168.178.194 proto udp comment 'AirPlay timing from audio-zhu'
```

### Verifying

```bash
systemctl status shairport-sync
journalctl -u shairport-sync -f     # follow while you pick it on the phone
aplay -L | grep -A1 shared_dac      # the shared PCM is defined
```

## Multi-room, later

If this ever needs to drive several rooms in sync, the shape changes: a Snapcast server on
this Pi that takes the sound from PipeWire, and Snapcast clients on the other endpoints.
