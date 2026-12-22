# Spotify Connect on a Raspberry Pi

A Pi that appears in everyone's Spotify app as a playback target. Selecting it
hands the stream over: Spotify's servers talk to the Pi directly, so the phone
that started the music can walk out of the building without stopping it.

- Playbook: [playbooks/spotify/spotify.yml](../playbooks/spotify/spotify.yml)
- Role: [roles/audio/librespot](../roles/audio/librespot/README.md)
- Install script: [scripts/rpi-install-lite.sh](../scripts/rpi-install-lite.sh)
- Runs on: a Raspberry Pi 3B, bare metal

Two conditions before any of it is worth setting up: **Spotify Premium is
required** (librespot cannot authenticate a free account), and the Connect
protocol is reverse-engineered, so a change at Spotify's end can break playback
for a week or two until upstream catches up.

## Why this one is not a container

Everything else here is a rootless Podman pod behind nginx. This is not, on
purpose. Connect discovery is mDNS on the host network and playback needs
`/dev/snd`, so a container would need host networking and the sound device
passed through — which is the whole machine, minus the convenience. There is no
persistent state to put on ZFS either: the endpoint streams, it stores nothing.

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
[the role's note](../roles/audio/librespot/README.md#wi-fi-power-saving) for why
that is an audio setting and not a power one.

## 1. Write the card

`rpi-install-lite.sh` downloads the current Raspberry Pi OS Lite (64-bit),
verifies it against the published SHA-256, writes it, and leaves a first-boot
script on the boot partition that sets the hostname, renames the stock user,
installs an SSH key, turns password authentication off and reboots. No monitor,
no keyboard, no wizard.

```fish
./scripts/rpi-install-lite.sh --list

sudo ./scripts/rpi-install-lite.sh \
  --device /dev/sdX \
  --hostname spotify \
  --user pi \
  --ssh-key ~/.ssh/id_ed25519.pub
```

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
audio_zhu ansible_host=audio-zhu.int.sebastianyue.de ansible_user=audiozhu ansible_ssh_private_key_file=~/.ssh/id_ed25519_rpi ansible_ssh_common_args='-o StrictHostKeyChecking=accept-new'

[spotify:vars]
ansible_python_interpreter=/usr/bin/python3
ansible_ssh_pass_auth=no
```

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

spotify_bitrate: 320
spotify_initial_volume: 45
spotify_volume_normalisation: true

# No dtoverlay: that is only for an I2S HAT. The onboard chip still goes off,
# so the USB card is the only one and its name stops moving between boots.
spotify_disable_onboard_audio: true
spotify_disable_bluetooth: true
```

For an **I²S DAC HAT** instead, add `spotify_dtoverlay: hifiberry-dac` and point
`spotify_alsa_device` at `hw:CARD=sndrpihifiberry,DEV=0`.

The endpoint itself holds no credentials — Spotify authentication happens in the
phone that selects it — so the only thing in the vault is the MQTT broker
password, below.

Every other knob is in
[roles/audio/librespot/defaults/main.yml](../roles/audio/librespot/defaults/main.yml),
and anything not covered there goes through `spotify_extra_env`.

## 3. Deploy

```bash
ansible-playbook -i inventories/production/hosts.ini playbooks/spotify/spotify.yml
```

…or ▶ on the playbook card in the **Playbook Runner** dashboard.

Expect a reboot on the first run: `config.txt` is read by the firmware, so the
DAC overlay only exists after one. That is handled (`spotify_allow_reboot`,
default true) — set it to false and the playbook tells you instead.

The device string is the one value that cannot be worked out from the control
node. Leave `spotify_alsa_device` unset for the first run: the playbook prints
the devices the Pi offers, and you fill it in and run again.

Tags: `boot-config` for `config.txt` and the overlay, `librespot` for the
package and its configuration, `airplay` for shairport-sync and the shared DAC
(below), `wifi` for the radio's power saving, `base` for unattended-upgrades,
`verify` for the final status check.

## Verifying

On the Pi:

```bash
systemctl status raspotify
journalctl -u raspotify -f          # follow while you select it in the app
aplay -L                            # the device strings
speaker-test -D hw:CARD=USB,DEV=0 -c 2               # is the DAC wired up
```

The endpoint should appear in Spotify's device list within seconds of the
service starting.

## When it does not appear

Discovery is mDNS, so the causes are, in order of likelihood:

1. **The phone is on a different VLAN or the guest network.** mDNS does not
   cross subnets without a reflector.
2. **avahi-daemon is not running.** The role installs and enables it; check
   `systemctl status avahi-daemon`.
3. **The account is not Premium.** Connect targets are not offered to free
   accounts.
4. **Upstream broke.** Check `journalctl -u raspotify` for authentication
   errors and the raspotify issue tracker.

Playback that stutters on WLAN is the radio, not the Pi — move it to ethernet
before changing anything else. Crackling on an I²S DAC is usually the mixer:
`spotify_mixer_type: softvol` (the default) keeps the full range in software,
which is what a board with no hardware mixer wants.

## Clicks during playback

Start in the journal, not in the config:

```bash
journalctl -u raspotify | grep -B4 "underrun occurred"
```

An underrun is the ALSA buffer having run dry. The PCM stops at its stop
threshold, `snd_pcm_recover` refills and restarts it, and the DAC gets a
discontinuity in its sample stream — one audible click per event. The line
above shows what librespot was doing at the time, which is usually the answer.

| What the journal shows | Where to look |
|---|---|
| Underruns landing on `Loading <track>` lines | the network — a fresh fetch and decode at every track change |
| `Throughput N kbps lower than minimum` nearby | the link, again; check `iw dev wlan0 link` for signal versus `get power_save` for latency |
| Underruns spread through a track, no pattern | not the network; check the USB path below |
| No underruns at all, but audible clicks | not ALSA — suspect the USB controller, the DAC's own clock, or interference |

A strong signal with collapsed throughput means latency, not bandwidth: that is
power saving, and `spotify_wifi_power_save: false` (the default) is what turns
it off.

Clicks with **no** underrun logged are a different fault and the journal will
not show them. On a Pi the usual cause is the `dwc_otg` USB controller running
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

It is the only secret involved, so it goes in the vault - never `env.yml`:

```fish
ansible-vault create inventories/production/group_vars/spotify/vault.yml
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

The DAC opens for one process at a time, so librespot and shairport-sync cannot
both hold `hw:CARD=USB,DEV=0`. With AirPlay on, the playbook writes
`/etc/asound.conf` with a dmix PCM, `shared_dac`, over `spotify_alsa_device`,
and points both players at that instead. `spotify_alsa_device` keeps meaning the
hardware; only what the players open changes.

The dmix slave runs at 44.1 kHz/16 bit — what both players send — with the same
500 ms buffer librespot asks for on its own, so a single source reaches the DAC
unconverted and the Wi-Fi headroom stays. If Spotify and AirPlay play at once,
you hear both mixed; stop one.

The players run as different users (librespot as root inside raspotify's user
namespace, shairport-sync as `shairport-sync`), which is why the dmix IPC is
keyed without the uid and mode `0666`.

### Deploying

```fish
ansible-playbook -i inventories/production/hosts.ini \
  playbooks/spotify/spotify.yml --tags boot-config,librespot,airplay,verify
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

If this ever needs to drive several rooms in sync, the shape changes: Snapcast
server on this Pi with librespot as a pipe source, Snapcast clients on the other
endpoints. The role would grow a `librespot_backend: pipe`; nothing else here
would move.
