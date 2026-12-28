# Spotify Soloist instead of librespot: design

Approach agreed 2026-12-28.

## Why

Since late December 2026 Spotify refuses the decryption keys librespot needs
(`error audio key 0 1`, [librespot#1649](https://github.com/librespot-org/librespot/issues/1649)).
audio-zhu still shows up in the app and accepts playback, then skips the whole queue in
silence. No version of librespot fixes this. Soloist is Spotify's own headless Connect player.

## Goals

- `audiozhu` plays from the Spotify app again, under the same name.
- AirPlay and the shutdown button in Home Assistant keep working as they do now.
- Nobody has to remember that Soloist builds expire.
- One variable switches back to librespot until Soloist has proven itself.

## Not in this version

- 24-bit lossless. The shared DAC runs at 16 bit/44.1 kHz. The DAC could do more, but that
  changes the AirPlay path too.
- One Soloist instance per person.
- An alert when updates fail for weeks. The failed unit is visible on the Pi only.

## Approaches

- **A. Soloist on the Pi, through PipeWire into the existing dmix device (chosen).** AirPlay
  is untouched and both players can still sound at once.
- **B. PipeWire owns the DAC and AirPlay plays through it too.** One mixer instead of two,
  but it needs PipeWire's PulseAudio server and a new AirPlay backend, for no audible gain.
- **C. Soloist in a container.** Still needs PipeWire on the host, and would add image builds
  that expire after 90 days.

## How it is built

```
Spotify app -> soloist -> PipeWire (+ WirePlumber) -+
                                                    +-> dmix "shared_dac" -> USB DAC
iPhone, desktop -> shairport-sync ------------------+
```

- System user `soloist` (group `audio`) runs three system units: `soloist-pipewire`,
  `soloist-wireplumber`, `soloist`.
- PipeWire has one fixed sink. WirePlumber only links streams to it; its hardware
  detection is off, or it would open the DAC directly and lock AirPlay out.
- PipeWire's per-user units are masked. Otherwise every SSH login would start a second
  PipeWire that reaches for the DAC.
- The API key comes from `spotify_soloist_api_key` in the vault and goes to
  `soloist setup-api-key` over stdin, never onto a command line.
- `soloist-update` runs 2 minutes after boot and daily. It installs a newer build only after
  that build has run on the Pi, and never interrupts music.
- The playback cache lives in RAM (100 MB), to spare the SD card.

## What was checked beforehand

In a container with the Pi's upstream versions (PipeWire 1.4.2, WirePlumber 0.5.8), on a real
but unused HDMI device:

| Question | Result |
| --- | --- |
| PipeWire without WirePlumber | plays nothing |
| PipeWire and an ALSA player on one dmix, either one starting first | both play to the end, no errors |
| Device after playback | released once idle |
| DAC missing when PipeWire starts | PipeWire exits, so its unit must keep retrying |
| Soloist without an API key | exits 1 |
| `soloist --version` | prints `build <unix time>`; expiry is 90 days later |
| Conditional download from Spotify | ignored, always the full file; `HEAD` does return an ETag |

## Known limits

- Spotify publishes no checksum or signature. HTTPS is the only protection of the download.
- Soloist stores one login. What happens when a second account selects the device is not
  documented; the first test on the Pi finds out.
- Not yet tested: Soloist itself on the Pi, and its device discovery next to avahi.
