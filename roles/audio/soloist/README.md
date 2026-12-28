# audio/soloist Role

Turns a 64-bit Raspberry Pi into a Spotify Connect speaker with
[Soloist](https://developer.spotify.com/documentation/soloist), Spotify's own
headless player. For pairing and troubleshooting see
[docs/spotify-relay.md](../../../docs/spotify-relay.md).

## How the sound gets out

Soloist cannot play to ALSA directly, so it gets a PipeWire of its own:

| Unit | Job |
|---|---|
| `soloist-pipewire` | one fixed output, `soloist_alsa_device`. Exits while the DAC is off and is retried every 5 seconds |
| `soloist-wireplumber` | connects Soloist to that output. Its hardware detection is off, or it would open the DAC itself and lock AirPlay out |
| `soloist` | the player |
| `soloist-update.timer` | runs `soloist-update.sh` 2 minutes after boot and at 05:00 |

All run as the system user `soloist`, except the updater, which runs as root.
PipeWire's own units for logged-in users are masked, so that an SSH login does
not start a second PipeWire.

## Updates

A Soloist build stops working 90 days after its build date. The updater installs
a newer build once it has run on this machine, and restarts the player only when
no music plays. Spotify publishes no checksum, so HTTPS is what protects the
download. `bash tests/soloist-update.sh` tests the script.

## The API key

It is passed to `soloist setup-api-key` over stdin and ends up in
`/var/lib/soloist`, next to the Spotify login. A SHA-256 of it beside them tells
the role whether the key has changed. Deleting that directory means pairing again.

## Variables

| Variable | Default | |
|---|---|---|
| `soloist_api_key` | required | belongs in a vault |
| `soloist_alsa_device` | required | `hw:CARD=...,DEV=...` or a PCM from `/etc/asound.conf`; 44.1 kHz, 16 bit |
| `soloist_device_name` | `inventory_hostname` | the name in the Spotify app |
| `soloist_initial_volume` | `50` | percent |
| `soloist_volume_normalization` | `normal` | `off`, `quiet`, `normal`, `loud`, `auto` |
| `soloist_cache_mb` | `100` | playback cache in RAM, at least 100 |

The only tag is `soloist`.
