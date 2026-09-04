# audio/librespot Role

Turns a Raspberry Pi into a Spotify Connect endpoint: it appears in everyone's
Spotify app, and playback is pulled from Spotify's servers by the Pi itself, so
the phone that started it can leave the network mid-song.

librespot is installed as [raspotify](https://github.com/dtcooper/raspotify) —
the same binary, packaged for Debian with an apt repository and a hardened
systemd unit, so upgrades come through `apt` like everything else here.

Two things to know before using it:

- **Spotify Premium is required.** librespot cannot authenticate a free account.
- **The protocol is reverse-engineered.** A change on Spotify's side can break
  playback until upstream catches up. This is the trade for not buying a
  hardware Connect device.

## What it does

1. Writes an `[all]` block into `/boot/firmware/config.txt` for the DAC overlay
   and, optionally, to switch off onboard audio, Bluetooth and WLAN. Any change
   here reboots the host (`librespot_allow_reboot`), because the firmware reads
   that file before Linux starts.
2. Installs the raspotify signing key, apt repository, `raspotify` and
   `alsa-utils`, and makes sure `avahi-daemon` is running — without mDNS the
   endpoint plays fine once selected but never appears to be selected.
3. Renders `/etc/raspotify/conf` from the `librespot_*` variables and restarts
   the service.

When `librespot_alsa_device` is unset the role prints the playback devices the
host offers, which is how you find the value to set.

## Variables

All in [defaults/main.yml](defaults/main.yml). The ones that matter:

| Variable | Default | |
|---|---|---|
| `librespot_device_name` | `inventory_hostname` | the name shown in the Spotify app |
| `librespot_alsa_device` | `""` (ALSA default) | e.g. `hw:CARD=sndrpihifiberry,DEV=0` |
| `librespot_bitrate` | `320` | 96, 160 or 320 |
| `librespot_mixer_type` | `softvol` | `alsa` hands volume to the card's mixer |
| `librespot_initial_volume` | `50` | percent |
| `librespot_volume_normalisation` | `true` | all tracks at about the same loudness |
| `librespot_dtoverlay` | `""` | `hifiberry-dac` for a PCM5102 board |
| `librespot_disable_onboard_audio` | `false` | switches off the 3.5 mm jack |
| `librespot_disable_audio_cache` | `true` | SD-card wear, for no gain on a LAN |
| `librespot_extra_env` | `{}` | any other `LIBRESPOT_*` variable |

Boolean librespot options are flags: present means true, absent means false.
`off` counts as **true**, which is why the template omits them entirely rather
than setting them to a value.

## Tags

| Tag | Covers |
|---|---|
| `boot-config` | `config.txt`, the DAC overlay, the reboot |
| `librespot` | repository, package, `/etc/raspotify/conf`, service |

## Verifying

```bash
systemctl status raspotify
journalctl -u raspotify -f
aplay -L                       # device strings
speaker-test -D <device> -c 2  # is the DAC wired up at all
```
