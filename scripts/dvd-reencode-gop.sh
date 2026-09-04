#!/bin/bash

# Re-encode library episodes onto a fixed GOP so Jellyfin stops stalling.
#
# The rips made before scripts/dvd-rip-episodes.sh pinned its GOP carry x264's
# defaults - keyint 250 with scenecut on - which scatters keyframes 1-10s
# apart. Jellyfin direct-plays these files by remuxing, so it can only start an
# HLS segment on a keyframe that already exists, yet it advertises a playlist
# of uniform 6s segments regardless. The two drift apart until the player can
# no longer match its playhead to a segment, loops on one adjacent pair at ~20
# requests a second, and gives up. See docs/dvd-ripping.md for the worked
# example on S02E03.
#
# Only the video is re-encoded. Audio and subtitles are stream-copied, so the
# AAC tracks and VobSub subtitles come through bit-exact and the sole quality
# cost is one extra generation of x264 on the video - which is why the default
# CRF here is lower (better) than the RF the rips were made at.
#
# Nothing is overwritten until the new file has been verified to actually have
# the regular keyframes this exists to produce.
#
# Usage:
#   ./scripts/dvd-reencode-gop.sh --season 2 --episode 3 --dry-run
#   ./scripts/dvd-reencode-gop.sh --season 2 --episode 3
#   ./scripts/dvd-reencode-gop.sh --season 2 --episode 3 --deliver

set -uo pipefail

# ============================================================================
# Defaults
# ============================================================================
SHOW="The Good Wife"
SEASON=""
EPISODES=""
ALL=0
STAGE="${HOME}/dvd-regop"

# 150 frames = 6s at PAL 25fps, matching Jellyfin's segment length exactly.
# An NTSC source needs 180 (29.97fps) or 144 (23.976fps).
KEYINT=150

# The rips were made at HandBrake RF 20. Re-encoding at the same value would
# visibly compound; 18 spends some bitrate to keep this generation close to
# the last one. Measured on S02E03 that costs about 8% file size - the 84GB
# library becomes roughly 91GB - and runs at ~11x realtime on the desktop,
# so about 4 minutes an episode.
CRF=18
PRESET=medium

DRY_RUN=0
DELIVER=0
BACKUP=1
FORCE=0

REMOTE_HOST="nfs-server@nfs-server.int.sebastianyue.de"
REMOTE_KEY="${HOME}/.ssh/id_ed25519_nfs-server"
REMOTE_BASE="/kubernetes/jellyfin/media/Shows/The Good Wife (2009) [tvdbid-95451]"
REMOTE_OWNER="1004:1004"

FAILED=0

log() {
  local level="$1"; shift
  printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${level}" "$*"
}

usage() {
  cat <<'EOF'
Usage: dvd-reencode-gop.sh [options]

Selection:
  --show NAME          show name (default "The Good Wife")
  --season N           season number (required unless --all)
  --episode LIST       episode numbers: "3", "3,4,7" or "1-12"
  --all                every episode of --season

Encoding:
  --keyint N           fixed GOP in frames (default 150 = 6s at PAL 25fps;
                       180 for NTSC 29.97fps, 144 for 23.976fps)
  --crf N              x264 CRF, lower is bigger/better (default 18)
  --preset NAME        x264 preset (default medium)

Output:
  --stage DIR          working directory (default ~/dvd-regop)
  --deliver            replace the episode on the NFS server after verifying
  --no-backup          do not keep the original as <name>.pre-gop.mkv on the
                       server; the media dataset is on ZFS, so snapshots are
                       still a fallback. Worth it for a bulk run - the library
                       is 84GB and backups would double it.
  --force              re-encode even if the source already has a fixed GOP
  --dry-run            show the plan and exit
  -h, --help           this text

Verification is not optional: an output whose keyframes are not on the grid is
rejected and never delivered, because that is the entire point of the re-encode.
EOF
}

# ============================================================================
# Argument parsing
# ============================================================================
while [[ $# -gt 0 ]]; do
  case "$1" in
    --show)     SHOW="$2"; shift 2 ;;
    --season)   SEASON="$2"; shift 2 ;;
    --episode)  EPISODES="$2"; shift 2 ;;
    --all)      ALL=1; shift ;;
    --keyint)   KEYINT="$2"; shift 2 ;;
    --crf)      CRF="$2"; shift 2 ;;
    --preset)   PRESET="$2"; shift 2 ;;
    --stage)    STAGE="$2"; shift 2 ;;
    --deliver)  DELIVER=1; shift ;;
    --no-backup) BACKUP=0; shift ;;
    --force)    FORCE=1; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) log ERROR "unknown option: $1"; usage; exit 1 ;;
  esac
done

for tool in ffmpeg ffprobe rsync ssh; do
  command -v "${tool}" >/dev/null || { log ERROR "${tool} is not installed"; exit 1; }
done

[[ -n "${SEASON}" ]] || { log ERROR "--season is required"; exit 1; }
[[ -n "${EPISODES}" || ${ALL} -eq 1 ]] || {
  log ERROR "pass --episode LIST or --all"; exit 1; }

SEASON_PAD=$(printf '%02d' "${SEASON}")
REMOTE_SEASON="${REMOTE_BASE}/Season ${SEASON_PAD}"
SSH=(ssh -n -i "${REMOTE_KEY}" -o BatchMode=yes -o ConnectTimeout=10 "${REMOTE_HOST}")

# ============================================================================
# Episode list
# ============================================================================
# "1-12" and "3,4,7" both land here as a plain list of integers.
#
# Validation is separate from expansion because the caller reads this through
# `mapfile < <(...)`, which runs it in a subshell - an exit here would kill
# only that subshell and let the run continue on a garbage episode list.
validate_episodes() {
  local spec="$1" p
  IFS=',' read -ra parts <<<"${spec}"
  for p in "${parts[@]}"; do
    [[ "${p}" =~ ^[0-9]+$ || "${p}" =~ ^[0-9]+-[0-9]+$ ]] || {
      log ERROR "cannot parse --episode value: ${p}"; return 1; }
    if [[ "${p}" =~ ^([0-9]+)-([0-9]+)$ ]] \
       && (( BASH_REMATCH[1] > BASH_REMATCH[2] )); then
      log ERROR "reversed --episode range: ${p}"; return 1
    fi
  done
}

expand_episodes() {
  local spec="$1" out=() p i
  IFS=',' read -ra parts <<<"${spec}"
  for p in "${parts[@]}"; do
    if [[ "${p}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      for ((i=BASH_REMATCH[1]; i<=BASH_REMATCH[2]; i++)); do out+=("$i"); done
    else
      out+=("${p}")
    fi
  done
  printf '%s\n' "${out[@]}"
}

if [[ ${ALL} -eq 1 ]]; then
  # Read the numbers off the server rather than assuming a contiguous season.
  mapfile -t EP_LIST < <("${SSH[@]}" "ls '${REMOTE_SEASON}'/*.mkv 2>/dev/null" \
    | grep -oiE 's[0-9]{2}e[0-9]{2}' | grep -oE '[0-9]{2}$' | sed 's/^0//' | sort -n -u)
  [[ ${#EP_LIST[@]} -gt 0 ]] || { log ERROR "no episodes found in ${REMOTE_SEASON}"; exit 1; }
else
  validate_episodes "${EPISODES}" || exit 1
  mapfile -t EP_LIST < <(expand_episodes "${EPISODES}")
  [[ ${#EP_LIST[@]} -gt 0 ]] || { log ERROR "--episode expanded to nothing"; exit 1; }
fi

log INFO "show:    ${SHOW}  season ${SEASON}"
log INFO "episodes: ${EP_LIST[*]}"
log INFO "encode:  x264 crf ${CRF} preset ${PRESET}, keyint ${KEYINT} (fixed GOP)"
log INFO "deliver: $([[ ${DELIVER} -eq 1 ]] && echo "yes, backup=$([[ ${BACKUP} -eq 1 ]] && echo on || echo off)" || echo "no - stage only")"
log INFO "stage:   ${STAGE}"

# ============================================================================
# Per-episode helpers
# ============================================================================

# Largest gap between keyframes, in seconds. This is both the check for whether
# a source needs doing at all and the acceptance test on the output.
max_keyframe_gap() {
  ffprobe -v error -select_streams v:0 -skip_frame nokey \
    -show_entries frame=pts_time -of csv=p=0 "$1" 2>/dev/null \
  | awk -F, '{t=$1+0; if(n++){d=t-p; if(d>m) m=d} p=t} END{printf "%.2f", m+0}'
}

duration_of() {
  ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null \
  | awk '{printf "%.0f", $1+0}'
}

# ============================================================================
# Main loop
# ============================================================================
mkdir -p "${STAGE}"
GRID=$(awk -v k="${KEYINT}" 'BEGIN{printf "%.2f", k/25}')
encoded=0; skipped=0

for ep in "${EP_LIST[@]}"; do
  EP_PAD=$(printf '%02d' "${ep}")
  TAG="S${SEASON_PAD}E${EP_PAD}"

  REMOTE_FILE=$("${SSH[@]}" "ls '${REMOTE_SEASON}'/*${TAG}*.mkv 2>/dev/null | head -1")
  if [[ -z "${REMOTE_FILE}" ]]; then
    log ERROR "${TAG}: not found in ${REMOTE_SEASON}"
    FAILED=1; continue
  fi
  BASE=$(basename "${REMOTE_FILE}")
  LOCAL_SRC="${STAGE}/${BASE}"
  LOCAL_OUT="${STAGE}/${BASE%.mkv}.regop.mkv"

  if [[ ${DRY_RUN} -eq 1 ]]; then
    log INFO "${TAG}: would re-encode ${BASE}"
    continue
  fi

  # --- fetch ---------------------------------------------------------------
  if [[ ! -f "${LOCAL_SRC}" ]]; then
    log INFO "${TAG}: fetching ${BASE}"
    rsync -a --partial -e "ssh -i ${REMOTE_KEY} -o BatchMode=yes" \
      "${REMOTE_HOST}:${REMOTE_FILE}" "${LOCAL_SRC}" || {
        log ERROR "${TAG}: fetch failed"; FAILED=1; continue; }
  fi

  SRC_GAP=$(max_keyframe_gap "${LOCAL_SRC}")
  SRC_DUR=$(duration_of "${LOCAL_SRC}")
  log INFO "${TAG}: source runtime ${SRC_DUR}s, largest keyframe gap ${SRC_GAP}s"

  # A source already on the grid is the thing we are trying to produce, so
  # re-encoding it would only cost a generation for nothing.
  if [[ ${FORCE} -eq 0 ]] \
     && awk -v g="${SRC_GAP}" -v t="${GRID}" 'BEGIN{exit !(g <= t + 0.5)}'; then
    log INFO "${TAG}: already on a ${GRID}s grid, skipping (--force to override)"
    skipped=$((skipped + 1)); continue
  fi

  # --- encode --------------------------------------------------------------
  # -map 0 keeps every stream, -c:a/-c:s copy keep audio and subtitles
  # bit-exact, and only the video is re-encoded. scenecut=0 with min-keyint
  # pinned to keyint is what makes the GOP a strict grid rather than an upper
  # bound - see the same options in dvd-rip-episodes.sh.
  log INFO "${TAG}: encoding (this is the slow part)"
  if ! ffmpeg -nostdin -v error -stats -y -i "${LOCAL_SRC}" \
        -map 0 -map_metadata 0 -map_chapters 0 \
        -c:v libx264 -preset "${PRESET}" -crf "${CRF}" \
        -x264opts "keyint=${KEYINT}:min-keyint=${KEYINT}:scenecut=0" \
        -c:a copy -c:s copy \
        -max_muxing_queue_size 2048 \
        "${LOCAL_OUT}"; then
    log ERROR "${TAG}: encode failed"
    rm -f "${LOCAL_OUT}"; FAILED=1; continue
  fi

  # --- verify --------------------------------------------------------------
  OUT_GAP=$(max_keyframe_gap "${LOCAL_OUT}")
  OUT_DUR=$(duration_of "${LOCAL_OUT}")
  log INFO "${TAG}: output runtime ${OUT_DUR}s, largest keyframe gap ${OUT_GAP}s"

  if ! awk -v g="${OUT_GAP}" -v t="${GRID}" 'BEGIN{exit !(g <= t + 0.5)}'; then
    log ERROR "${TAG}: keyframes are still ${OUT_GAP}s apart, expected <= ${GRID}s - not delivering"
    FAILED=1; continue
  fi
  # A short output means a truncated encode, which verification of the
  # keyframe grid alone would happily pass.
  if ! awk -v a="${SRC_DUR}" -v b="${OUT_DUR}" 'BEGIN{exit !(b >= a - 2 && b <= a + 2)}'; then
    log ERROR "${TAG}: runtime changed ${SRC_DUR}s -> ${OUT_DUR}s - not delivering"
    FAILED=1; continue
  fi

  SRC_MB=$(( $(stat -c%s "${LOCAL_SRC}") / 1048576 ))
  OUT_MB=$(( $(stat -c%s "${LOCAL_OUT}") / 1048576 ))
  log INFO "${TAG}: verified. ${SRC_MB}MB -> ${OUT_MB}MB"
  encoded=$((encoded + 1))

  # --- deliver -------------------------------------------------------------
  if [[ ${DELIVER} -eq 1 ]]; then
    log INFO "${TAG}: delivering"
    # Every remote write goes through sudo: the media dataset is owned by the
    # jellyfin uid (1004), not by the SSH user, so a plain cp or rsync lands
    # on "Permission denied". Same reason dvd-rip-episodes.sh delivers with
    # --rsync-path="sudo rsync".
    if [[ ${BACKUP} -eq 1 ]]; then
      # An explicit test rather than `cp -n`, whose behaviour coreutils warns
      # is non-portable and due to change.
      if ! "${SSH[@]}" "test -e '${REMOTE_FILE%.mkv}.pre-gop.mkv' \
             || sudo cp '${REMOTE_FILE}' '${REMOTE_FILE%.mkv}.pre-gop.mkv'"; then
        log ERROR "${TAG}: backup failed, not replacing"; FAILED=1; continue
      fi
    fi
    # Upload beside the target and move into place, so an interrupted transfer
    # never leaves a half-written episode where Jellyfin can index it.
    if rsync -a --partial --rsync-path="sudo rsync" \
         -e "ssh -i ${REMOTE_KEY} -o BatchMode=yes" \
         "${LOCAL_OUT}" "${REMOTE_HOST}:${REMOTE_FILE}.incoming" \
       && "${SSH[@]}" "sudo chown ${REMOTE_OWNER} '${REMOTE_FILE}.incoming' \
             && sudo chmod 644 '${REMOTE_FILE}.incoming' \
             && sudo mv -f '${REMOTE_FILE}.incoming' '${REMOTE_FILE}'"; then
      log INFO "${TAG}: delivered"
    else
      log ERROR "${TAG}: delivery failed"
      "${SSH[@]}" "sudo rm -f '${REMOTE_FILE}.incoming'" 2>/dev/null
      FAILED=1
    fi
  fi
done

log INFO "done: ${encoded} encoded, ${skipped} already on the grid"
if [[ ${DELIVER} -eq 1 && ${encoded} -gt 0 ]]; then
  log INFO "trigger a Jellyfin library scan, then check playback past the old stall point"
fi
exit ${FAILED}
