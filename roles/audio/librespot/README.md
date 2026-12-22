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
   that file before Linux starts. `dtparam=audio=off` is preceded by an empty
   `dtoverlay=`: a `dtparam` applies to the overlay loaded last, and the stock
   file loads `vc4-kms-v3d` above the block, so without it the parameter
   switches off HDMI audio and leaves the 3.5 mm jack alone.
2. Installs the raspotify signing key, apt repository, `raspotify` and
   `alsa-utils`, and makes sure `avahi-daemon` is running — without mDNS the
   endpoint plays fine once selected but never appears to be selected.
3. Renders `/etc/raspotify/conf` from the `librespot_*` variables and restarts
   the service.
4. Turns Wi-Fi power saving off on a wireless host, unless
   `librespot_wifi_power_save` asks for it back — see below.

When `librespot_alsa_device` is unset the role prints the playback devices the
host offers, which is how you find the value to set.

## Wi-Fi power saving

Off by default, and not a power-consumption preference: the radio parks itself
between beacons and catches up in bursts, which leaves the bandwidth intact and
the latency floor gone, in spikes of hundreds of milliseconds. librespot's ALSA
buffer is 500 ms, so a bad enough spike empties it — the PCM hits its stop
threshold, `snd_pcm_recover` restarts it, and the discontinuity that reaches the
DAC is an audible click.

It is applied twice on purpose. A drop-in at
`/etc/NetworkManager/conf.d/wifi-powersave.conf` covers every connection from
the next activation onward; `iw dev wlan0 set power_save off` covers the link
that is already up, because NetworkManager only reads that drop-in when a
connection is activated and re-activating the interface would cut the SSH
session the role is running over.

Nothing here runs on a host with no `librespot_wifi_interface`, so an endpoint
on ethernet skips it entirely.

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
| `librespot_wifi_power_save` | `false` | the radio's sleep bursts are an audible click |
| `librespot_extra_env` | `{}` | any other `LIBRESPOT_*` variable |

Boolean librespot options are flags: present means true, absent means false.
`off` counts as **true**, which is why the template omits them entirely rather
than setting them to a value.

## Tags

| Tag | Covers |
|---|---|
| `boot-config` | `config.txt`, the DAC overlay, the reboot |
| `librespot` | repository, package, `/etc/raspotify/conf`, service |
| `wifi` | Wi-Fi power saving, on the running link and for later ones |

## Verifying

```bash
systemctl status raspotify
journalctl -u raspotify -f
aplay -L                       # device strings
speaker-test -D <device> -c 2  # is the DAC wired up at all
iw dev wlan0 get power_save    # should say off on a wireless host
```

Clicks during playback are worth chasing in the journal before anything else:

```bash
journalctl -u raspotify | grep -c "underrun occurred"
```

Each one is the buffer having run dry, and each one is audible.
