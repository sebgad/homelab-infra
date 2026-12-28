#!/bin/bash
# Installs the current Soloist build and restarts the service when no music
# plays. Builds stop working 90 days after their build date, so this runs after
# every boot and once a day (soloist-update.timer).
#
# Spotify publishes no checksum: HTTPS protects the download, and a build is
# only installed after it has run on this machine. Runs as root; the new build
# itself runs as the user soloist.
#
# Tested by tests/soloist-update.sh.
set -Eeuo pipefail
trap 'exit 1' ERR

url=${SOLOIST_URL:-https://soloist-builds.spotifycdn.com/soloist_release_arm64.tar.gz}
proto=${SOLOIST_PROTO:-=https}
bin=${SOLOIST_BIN:-/usr/local/bin/soloist}
state=${SOLOIST_STATE:-/var/lib/soloist-update}
data=${SOLOIST_DATA:-/var/lib/soloist}
pending=${SOLOIST_PENDING:-/run/soloist-restart-pending}
read -ra as_soloist <<<"${SOLOIST_RUN-runuser -u soloist --}"

fetch() {
  curl --fail --silent --show-error --location --proto "$proto" --proto-redir "$proto" \
    --connect-timeout 20 --max-time 600 --retry 3 "$@" "$url"
}

build_time() { # <binary>: prints its build time, nothing if it does not run
  "${as_soloist[@]}" "$1" --version 2>/dev/null | sed -nE 's/^soloist .* build ([0-9]+) .*/\1/p' || true
}

save_etag() {
  mkdir -p "$state"
  printf '%s\n' "$etag" >"$state/etag"
}

update() {
  # Spotify ignores If-None-Match, so the comparison has to happen here.
  etag=$(fetch --head | tr -d '\r' | sed -nE 's/^etag: *//Ip' | tail -n 1)
  if [ -x "$bin" ] && [ -n "$etag" ] && [ "$etag" = "$(cat "$state/etag" 2>/dev/null)" ]; then
    return
  fi

  # Beside the installed build, so that the mv below replaces it in one step.
  tmp=$(mktemp -d "$(dirname "$bin")/.soloist-update.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  chmod 0755 "$tmp"
  fetch --output "$tmp/soloist.tar.gz"
  tar -xzf "$tmp/soloist.tar.gz" -C "$tmp" --no-same-owner soloist
  chmod 0755 "$tmp/soloist"

  local new old
  new=$(build_time "$tmp/soloist")
  if [ -z "$new" ]; then
    echo "The downloaded build does not run, keeping the installed one" >&2
    exit 1
  fi
  old=$([ ! -x "$bin" ] || build_time "$bin")
  if [ "$new" -gt "${old:-0}" ]; then
    mv -f "$tmp/soloist" "$bin"
    touch "$pending"
    echo "Installed the build of $(date -d "@$new" +%F), it expires on $(date -d "@$((new + 90 * 86400))" +%F)"
  fi
  save_etag
}

music_plays() {
  "${as_soloist[@]}" "$bin" ctl now --json -D "$data" 2>/dev/null |
    python3 -c 'import json, sys; sys.exit(json.load(sys.stdin).get("status") not in ("playing", "buffering"))' 2>/dev/null
}

update

# Also when nothing was installed: the service may have failed on an expired
# build, or music may have been playing after the last update.
if systemctl is-enabled --quiet soloist.service; then
  if systemctl is-failed --quiet soloist.service || { [ -e "$pending" ] && ! music_plays; }; then
    systemctl restart soloist.service
    rm -f "$pending"
  fi
else
  rm -f "$pending"
fi
