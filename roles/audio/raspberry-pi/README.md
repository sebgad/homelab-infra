# audio/raspberry-pi Role

Prepares a Raspberry Pi for the audio players that run on it
([soloist](../soloist/README.md) or [librespot](../librespot/README.md), and
shairport-sync). It runs before them.

## What it does

1. Writes an `[all]` block into `/boot/firmware/config.txt` for the DAC overlay
   and, optionally, to switch off onboard audio, Bluetooth and WLAN. Any change
   here reboots the host (`rpi_allow_reboot`), because the firmware reads that
   file before Linux starts. `dtparam=audio=off` is preceded by an empty
   `dtoverlay=`: a `dtparam` applies to the overlay loaded last, and the stock
   file loads `vc4-kms-v3d` above the block, so without it the parameter
   switches off HDMI audio and leaves the 3.5 mm jack alone.
2. Turns Wi-Fi power saving off on a wireless host, unless
   `rpi_wifi_power_save` asks for it back.
3. Makes sure `avahi-daemon` is running.

The block in `config.txt` is still marked `librespot`, after the role this came
from. Renaming the marker would add a second block and reboot the Pi.

## Wi-Fi power saving

Off by default, and not a power-consumption preference: the radio parks itself
between beacons and catches up in bursts, which leaves the bandwidth intact and
the latency floor gone, in spikes of hundreds of milliseconds. The players' ALSA
buffer is 500 ms, so a bad enough spike empties it — the PCM hits its stop
threshold, `snd_pcm_recover` restarts it, and the discontinuity that reaches the
DAC is an audible click.

It is applied twice on purpose. A drop-in at
`/etc/NetworkManager/conf.d/wifi-powersave.conf` covers every connection from
the next activation onward; `iw dev wlan0 set power_save off` covers the link
that is already up, because NetworkManager only reads that drop-in when a
connection is activated and re-activating the interface would cut the SSH
session the role is running over.

Nothing here runs on a host with no `rpi_wifi_interface`, so an endpoint
on ethernet skips it entirely.

## Variables

All in [defaults/main.yml](defaults/main.yml).

| Variable | Default | |
|---|---|---|
| `rpi_dtoverlay` | `""` | `hifiberry-dac` for a PCM5102 board |
| `rpi_disable_onboard_audio` | `false` | switches off the 3.5 mm jack |
| `rpi_disable_bluetooth`, `rpi_disable_wifi` | `false` | |
| `rpi_allow_reboot` | `true` | `false` only reports that a reboot is due |
| `rpi_wifi_power_save` | `false` | the radio's sleep bursts are an audible click |
| `rpi_wifi_interface` | `wlan0` | |
| `rpi_manage_avahi` | `true` | |

## Tags

| Tag | Covers |
|---|---|
| `boot-config` | `config.txt`, the DAC overlay, the reboot |
| `wifi` | Wi-Fi power saving, on the running link and for later ones |
| `soloist`, `librespot`, `airplay` | avahi |
