#!/bin/bash

# Rip multi-episode TV DVDs into per-episode MKVs for the Jellyfin library.
#
# One disc of a season box set holds several episodes as separate DVD titles,
# plus extras and usually a "play all" title that concatenates the lot. This
# script scans a source, keeps only the titles whose runtime falls inside an
# episode-length window, and encodes each one to
#
#   <Show> S<season>E<episode>.mkv
#
# A source is either the optical drive or a DVD image on disk, so a season can
# be archived once with --iso-archive and re-extracted later without the discs.
#
# Two modes:
#
#   single   one source. Episode numbers come from --start-episode or a saved
#            counter that survives across discs - which is what makes the
#            udev/systemd automation in docs/dvd-ripping.md work unattended.
#   batch    --iso-dir, every image in a directory, ordered by the season and
#            disc numbers in its filename, numbered per season.
#
# Both ask the NFS server which episodes it already holds and skip those, so
# pointing this at a whole box set costs only the missing episodes.
#
# Defaults match the encode already in the library (H.264, PAL DVD resolution,
# AAC 5.1 + AAC stereo, ~500 MB/episode). Run --dry-run first: it prints the
# whole plan without touching the encoder.

set -uo pipefail

# ============================================================================
# Defaults
# ============================================================================
DEVICE="/dev/sr0"
ISO_DIR=""
SHOW="The Good Wife"
SEASON=1
STAGE="${HOME}/dvd-rips"

# Episode-length window in minutes. Below MIN is a featurette, above MAX is the
# "play all" title - both are what we are filtering out. PAL runs 4% short of
# the NTSC runtime, so a 44 min episode arrives as ~42 min.
MIN_MINUTES=35
MAX_MINUTES=60

# HandBrake audio track selection. "1,1" encodes source track 1 twice: once as
# 5.1, once downmixed to stereo, mirroring the existing files. Check the
# --dry-run audio listing before trusting this on a non-English release.
AUDIO_TRACKS="1,1"
QUALITY=20
# Fixed GOP, in frames. Jellyfin remuxes rather than transcodes for direct
# play, so it can only cut HLS segments at a keyframe - but it advertises a
# playlist of uniform 6s segments regardless. x264's defaults (keyint 250,
# scenecut on) put keyframes 1-10s apart, so the real segments drift from the
# advertised grid until the player can no longer match playhead to segment and
# loops on one pair of segments until it gives up. 150 = 6s at PAL 25fps;
# override for an NTSC source (180 for 29.97fps, 144 for 23.976fps).
KEYINT=150

START_EPISODE=""
DRY_RUN=0
ISO_ARCHIVE=0
NO_EJECT=0
DELIVER=0
DELIVER_ONLY=0
FORCE_SEASON=0
NO_PREFLIGHT=0

declare -A SEASON_START=()      # season -> first episode number, from --season-start
declare -A LIBRARY_EPISODES=()  # season -> " 1 2 ... " of episodes already on the server
declare -A LIBRARY_FETCHED=()   # season -> 1 once the lookup has run

# Delivery target on the NFS server.
REMOTE_HOST="nfs-server@nfs-server.int.sebastianyue.de"
REMOTE_KEY="${HOME}/.ssh/id_ed25519_nfs-server"
REMOTE_BASE="/kubernetes/jellyfin/media/Shows/The Good Wife (2009) [tvdbid-95451]"
REMOTE_OWNER="1004:1004"

TMPDIR_RUN=$(mktemp -d)
trap 'rm -rf "${TMPDIR_RUN}"' EXIT

log() {
  local level="$1"; shift
  printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${level}" "$*"
}

usage() {
  cat <<'EOF'
Usage: dvd-rip-episodes.sh [options]

Source (pick one):
  --device PATH        optical device or a .iso on disk (default /dev/sr0)
  --iso-dir DIR        batch mode: every *.iso in DIR, ordered by the season
                       and disc numbers in each filename

Naming:
  --show NAME          show name used in the filename
  --season N           season number (single-source mode only; batch mode
                       reads the season from each filename)
  --start-episode N    first episode on THIS disc; resets the saved counter.
                       Omit on discs 2..n to continue where the last disc ended.
  --season-start S:E   batch mode: season S starts at episode E. Repeatable.
                       Needed when a season's images do not start at disc 1.

Selection:
  --min-minutes N      shortest title treated as an episode (default 35)
  --max-minutes N      longest title treated as an episode (default 70)
  --audio-tracks LIST  HandBrake --audio value (default 1,1)
  --quality N          x264 RF, lower is bigger/better (default 20)
  --keyint N           fixed GOP length in frames, so HLS segments line up
                       with the uniform grid Jellyfin advertises (default 150,
                       = 6s at PAL 25fps; use 180 for NTSC 29.97fps)
  --no-preflight       do not ask the server which episodes already exist
  --force-season       rip even if the source label names a different season

Output:
  --dest DIR           staging directory (default ~/dvd-rips)
  --iso-archive        also store a raw ISO of the disc before encoding
                       (ignored when the source is already an image)
  --deliver            rsync finished episodes to the NFS server
  --deliver-only       deliver what is already staged and exit; no source is
                       read and nothing is encoded
  --no-eject           leave the disc in the drive when done
  --auto               unattended mode: --deliver --iso-archive, eject at end
  --dry-run            show the plan and exit
  -h, --help           this text
EOF
}

# ============================================================================
# Argument parsing
# ============================================================================
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)        DEVICE="$2"; shift 2 ;;
    --iso-dir)       ISO_DIR="$2"; shift 2 ;;
    --show)          SHOW="$2"; shift 2 ;;
    --season)        SEASON="$2"; shift 2 ;;
    --start-episode) START_EPISODE="$2"; shift 2 ;;
    --season-start)
      if [[ "$2" =~ ^([0-9]{1,2}):([0-9]{1,3})$ ]]; then
        SEASON_START[$((10#${BASH_REMATCH[1]}))]="${BASH_REMATCH[2]}"
      else
        log ERROR "--season-start expects SEASON:EPISODE, got: $2"; exit 1
      fi
      shift 2 ;;
    --dest)          STAGE="$2"; shift 2 ;;
    --min-minutes)   MIN_MINUTES="$2"; shift 2 ;;
    --max-minutes)   MAX_MINUTES="$2"; shift 2 ;;
    --audio-tracks)  AUDIO_TRACKS="$2"; shift 2 ;;
    --quality)       QUALITY="$2"; shift 2 ;;
    --keyint)        KEYINT="$2"; shift 2 ;;
    --iso-archive)   ISO_ARCHIVE=1; shift ;;
    --deliver)       DELIVER=1; shift ;;
    --deliver-only)  DELIVER_ONLY=1; DELIVER=1; shift ;;
    --no-eject)      NO_EJECT=1; shift ;;
    --no-preflight)  NO_PREFLIGHT=1; shift ;;
    --force-season)  FORCE_SEASON=1; shift ;;
    --auto)          DELIVER=1; ISO_ARCHIVE=1; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               log ERROR "unknown argument: $1"; usage; exit 1 ;;
  esac
done

for tool in HandBrakeCLI jq; do
  command -v "${tool}" >/dev/null || { log ERROR "${tool} is not installed"; exit 1; }
done

# ============================================================================
# Label parsing
# ============================================================================
# Box sets stamp season and disc into the volume label (GOOD_WIFE_S1_D1), and
# --iso-archive names images after that label, so the same two helpers read both
# a disc and a filename. The leading [^a-z0-9] guard is what stops the D in
# GOOD, or a digit run like GOOD2, from registering as a disc number.
label_season() {
  grep -oiE '(^|[^a-z0-9])s(eason)?_?0*[0-9]{1,2}([^0-9]|$)' <<<"$1" \
    | grep -oE '[0-9]{1,2}' | head -1
}

label_disc() {
  grep -oiE '(^|[^a-z0-9])d(isc|isk)?_?0*[0-9]{1,2}([^0-9]|$)' <<<"$1" \
    | grep -oE '[0-9]{1,2}' | head -1
}

# ============================================================================
# Library pre-flight
# ============================================================================
# Without this, re-running a box set re-encodes every episode already in the
# library and then throws the result away at the rsync (--ignore-existing) -
# hours of CPU per season. So a failed lookup stops the run rather than quietly
# falling back to encoding everything.
fetch_library() {
  local season="$1"
  [[ -n "${LIBRARY_FETCHED[${season}]:-}" ]] && return 0

  if [[ ${NO_PREFLIGHT} -eq 1 ]]; then
    LIBRARY_EPISODES[${season}]=" "
    LIBRARY_FETCHED[${season}]=1
    return 0
  fi

  local season_dir episodes rc
  season_dir=$(printf 'Season %02d' "${season}")

  episodes=$(ssh -n -i "${REMOTE_KEY}" -o BatchMode=yes -o ConnectTimeout=15 \
    "${REMOTE_HOST}" \
    "sudo find '${REMOTE_BASE}/${season_dir}' -maxdepth 1 -name '*.mkv' -printf '%f\n' 2>/dev/null \
     | grep -oE 'E[0-9]+' | tr -d 'E' | sort -u" 2>/dev/null)
  rc=$?

  if [[ ${rc} -ne 0 ]]; then
    log ERROR "could not read the library on ${REMOTE_HOST}"
    log ERROR "without it every episode would be re-encoded and then discarded on delivery"
    log ERROR "fix the connection, or pass --no-preflight to encode regardless"
    return 1
  fi

  # Space-delimited on both ends, leading zeros stripped, so a substring test
  # cannot match across numbers: " 2 " never matches inside " 21 22 ".
  LIBRARY_EPISODES[${season}]=" $(awk 'NF{printf "%d ", $1}' <<<"${episodes}")"
  LIBRARY_FETCHED[${season}]=1

  log INFO "library already holds $(wc -w <<<"${LIBRARY_EPISODES[${season}]}") episode(s) of season ${season}"
  return 0
}

in_library() {
  local season="$1" episode="$2"
  [[ "${LIBRARY_EPISODES[${season}]:-}" == *" $((10#${episode})) "* ]]
}

# ============================================================================
# Scan
# ============================================================================
# Fills SCAN_JSON, DISC_NAME, TITLE_COUNT, EPISODE_TITLES.
scan_source() {
  local src="$1"
  local scan_err="${TMPDIR_RUN}/scan.err"

  log INFO "scanning ${src}"

  # HandBrake's JSON scan is the parseable one; the human-readable output
  # changes shape between releases. DVDCSS_VERBOSE=2 makes libdvdcss - which
  # HandBrake's libdvdread loads for us - say on stderr whether it found the
  # source scrambled and went through key exchange.
  # </dev/null on every HandBrakeCLI call: it reads stdin, and these run inside
  # while-read loops. Without it HandBrake eats the loop's own input and every
  # second disc - or every second episode - disappears with no error at all.
  SCAN_JSON=$(DVDCSS_VERBOSE=2 HandBrakeCLI --json --scan -i "${src}" --title 0 \
      </dev/null 2>"${scan_err}" \
    | sed -n '/^JSON Title Set:/,$p' | sed '1s/^JSON Title Set: *//')

  if [[ -z "${SCAN_JSON}" ]] || ! jq -e . >/dev/null 2>&1 <<<"${SCAN_JSON}"; then
    log ERROR "could not read a title list from ${src}"
    log ERROR "is a DVD inserted, and is libdvdcss installed for a CSS-protected source?"
    return 1
  fi

  DISC_NAME=$(jq -r '.TitleList[0].Name // "unknown"' <<<"${SCAN_JSON}")
  TITLE_COUNT=$(jq '.TitleList | length' <<<"${SCAN_JSON}")

  local css_state
  # "unknown" is a real answer: an older libdvdcss may not log the line, and a
  # raw dd image carries no lead-in disc key, so it decrypts by cracking title
  # keys instead of announcing a key exchange.
  if grep -qi 'disc is scrambled' "${scan_err}"; then
    css_state="CSS - libdvdcss decrypted this source"
  elif grep -qi 'disc is not scrambled' "${scan_err}"; then
    css_state="none - source is not scrambled"
  else
    css_state="unknown - libdvdcss did not report either way"
  fi

  log INFO "source: ${DISC_NAME} (${TITLE_COUNT} titles)"
  log INFO "copy protection: ${css_state}"

  # Third column is the title's chapter durations, which is what the de-dup
  # below compares. Index and seconds stay in columns 1 and 2 so the callers
  # can keep reading two fields.
  local all_titles
  all_titles=$(jq -r '
    .TitleList[]
    | [ .Index,
        (.Duration.Hours * 3600 + .Duration.Minutes * 60 + .Duration.Seconds),
        ( [ .ChapterList[]
            | .Duration.Hours * 3600 + .Duration.Minutes * 60 + .Duration.Seconds
          ] | join(",") )
      ] | @tsv' <<<"${SCAN_JSON}")

  # Keep titles inside the episode window, then drop duplicates: pressings often
  # expose the same episode more than once (alternate angles, chapter-play
  # entries). A duplicate is the same PGC, so its chapter breakdown matches
  # exactly and the first occurrence wins.
  #
  # Total runtime is NOT enough to tell two titles apart here. Episodes of one
  # series are cut to the same broadcast slot and DVD runtimes are quantised to
  # whole frames, so two different episodes landing on the identical second is
  # routine - on THE_GOOD_WIFE_S2_D1 titles 5 and 8 are both 41m39s. Keying on
  # runtime dropped title 8 as a duplicate and the disc silently gave up an
  # episode, taking the saved counter with it.
  EPISODE_TITLES=$(
    awk -F'\t' -v lo="$((MIN_MINUTES * 60))" -v hi="$((MAX_MINUTES * 60))" '
      $2 >= lo && $2 <= hi {
        # A title HandBrake reports without chapters has an empty fingerprint;
        # keying on that would fold every such title into one. Fall back to the
        # index, which never collides, so it is kept instead.
        key = ($3 == "" ? "index:" $1 : $3)
        if (!(key in seen)) { seen[key] = 1; print $1 "\t" $2 }
      }' <<<"${all_titles}"
  )

  if [[ -z "${EPISODE_TITLES}" ]]; then
    log ERROR "no title between ${MIN_MINUTES} and ${MAX_MINUTES} minutes"
    log ERROR "all titles on this source, as index/seconds:"
    cut -f1,2 <<<"${all_titles}" >&2
    log ERROR "widen the window with --min-minutes / --max-minutes"
    return 1
  fi

  return 0
}

# ============================================================================
# Archive
# ============================================================================
# The encoded MKVs are a derived artifact. An ISO is the actual backup of the
# disc: if the library copy is ever lost again, it re-encodes without hunting
# down the physical box set.
archive_iso() {
  local src="$1" out_dir="$2"
  local name="${DISC_NAME}"

  # Some sets stamp every disc with an identical label. Naming the image after
  # the label alone then means disc 2 finds disc 1's file, logs "already
  # archived" and is silently never captured. When the label carries no disc
  # number, fall back to a fingerprint that does separate the discs.
  if [[ -z "$(label_disc "${DISC_NAME}")" ]]; then
    local total
    total=$(jq '[.TitleList[]
                 | .Duration.Hours * 3600 + .Duration.Minutes * 60 + .Duration.Seconds]
                | add' <<<"${SCAN_JSON}")
    name="${DISC_NAME}-${TITLE_COUNT}t-${total}s"
    log INFO "label carries no disc number; fingerprinting the image as ${name}"
  fi

  local iso_path="${out_dir}/iso/${name}.iso"
  mkdir -p "${out_dir}/iso"

  if [[ -f "${iso_path}" ]]; then
    log INFO "ISO already archived, skipping: ${iso_path}"
    return 0
  fi

  log INFO "archiving raw disc image to ${iso_path}"
  # conv=noerror,sync so a scratched sector degrades one block instead of
  # aborting the whole image.
  if dd if="${src}" of="${iso_path}.partial" bs=1M conv=noerror,sync status=progress; then
    mv -f "${iso_path}.partial" "${iso_path}"
    log INFO "ISO archived ($(du -h "${iso_path}" | cut -f1))"
  else
    log WARN "ISO archive failed, continuing with the encode"
    rm -f "${iso_path}.partial"
  fi
}

# ============================================================================
# Deliver
# ============================================================================
deliver_season() {
  local season="$1" out_dir="$2"
  local season_dir remote_dir
  season_dir=$(printf 'Season %02d' "${season}")
  remote_dir="${REMOTE_BASE}/${season_dir}"

  compgen -G "${out_dir}/*.mkv" >/dev/null || return 0

  log INFO "delivering to ${REMOTE_HOST}:${remote_dir}"

  ssh -n -i "${REMOTE_KEY}" -o BatchMode=yes "${REMOTE_HOST}" \
    "sudo mkdir -p '${remote_dir}' && sudo chown ${REMOTE_OWNER} '${remote_dir}'"

  # --rsync-path with sudo because the media dataset is root-owned;
  # --ignore-existing so a re-run never overwrites an episode already accepted.
  if rsync -av --ignore-existing --progress \
      --rsync-path="sudo rsync" \
      -e "ssh -i ${REMOTE_KEY} -o BatchMode=yes" \
      "${out_dir}"/*.mkv \
      "${REMOTE_HOST}:${remote_dir}/"; then
    ssh -n -i "${REMOTE_KEY}" -o BatchMode=yes "${REMOTE_HOST}" \
      "sudo chown -R ${REMOTE_OWNER} '${remote_dir}' && sudo chmod 644 '${remote_dir}'/*.mkv"
    log INFO "delivered - trigger a Jellyfin library scan when the season is complete"
    return 0
  fi

  log ERROR "delivery failed; the files are still in ${out_dir}"
  return 1
}

# ============================================================================
# Process one source
# ============================================================================
# Sets EPISODES_ON_SOURCE so the caller can advance its counter, and
# PROCESS_FAILED for a non-fatal error partway through. Every episode title
# consumes a number whether or not it gets encoded - otherwise skipping one
# already in the library would renumber everything after it.
process_source() {
  local src="$1" season="$2" first_episode="$3"
  local is_device=0
  [[ -b "${src}" ]] && is_device=1

  EPISODES_ON_SOURCE=0
  PROCESS_FAILED=0

  scan_source "${src}" || return 1

  local label_s
  label_s=$(label_season "${DISC_NAME}")
  if [[ -n "${label_s}" ]] && [[ $((10#${label_s})) -ne $((10#${season})) ]]; then
    log ERROR "source label says season ${label_s}, but season ${season} was requested"
    log ERROR "label: ${DISC_NAME}"
    if [[ ${FORCE_SEASON} -eq 0 ]]; then
      log ERROR "refusing - this would file season ${label_s} episodes as season ${season}"
      log ERROR "use the right source, or pass --force-season if the label is wrong"
      return 1
    fi
    log WARN "--force-season given, continuing despite the mismatch"
  fi

  EPISODES_ON_SOURCE=$(wc -l <<<"${EPISODE_TITLES}")

  fetch_library "${season}" || return 1

  local season_dir out_dir
  season_dir=$(printf 'Season %02d' "${season}")
  out_dir="${STAGE}/${SHOW} ${season_dir}"

  echo
  log INFO "plan - ${EPISODES_ON_SOURCE} episode(s) from ${TITLE_COUNT} titles:"
  local ep="${first_episode}" index seconds mark
  while IFS=$'\t' read -r index seconds; do
    mark=""
    in_library "${season}" "${ep}" && mark="   [already in library, will skip]"
    printf '        title %-3s %3d min  ->  %s S%02dE%02d.mkv%s\n' \
      "${index}" "$((seconds / 60))" "${SHOW}" "${season}" "${ep}" "${mark}"
    ep=$((ep + 1))
  done <<<"${EPISODE_TITLES}"
  echo

  if [[ ${DRY_RUN} -eq 1 ]]; then
    log INFO "audio tracks on the first episode title, to check --audio-tracks:"
    local first_index
    first_index=$(head -1 <<<"${EPISODE_TITLES}" | cut -f1)
    jq -r --argjson i "${first_index}" '
      .TitleList[] | select(.Index == $i) | .AudioList
      | to_entries[]
      | "        track \(.key + 1): \(.value.Description // "unknown")"' <<<"${SCAN_JSON}"
    echo
    log INFO "dry run - nothing encoded"
    return 0
  fi

  mkdir -p "${out_dir}"

  if [[ ${ISO_ARCHIVE} -eq 1 ]]; then
    if [[ ${is_device} -eq 1 ]]; then
      archive_iso "${src}" "${out_dir}"
    else
      log INFO "source is already an image, not re-archiving it"
    fi
  fi

  local encoded=0 skipped=0 out_file
  ep="${first_episode}"

  while IFS=$'\t' read -r index seconds; do
    out_file=$(printf '%s/%s S%02dE%02d.mkv' "${out_dir}" "${SHOW}" "${season}" "${ep}")

    if in_library "${season}" "${ep}"; then
      log INFO "already in library, skipping: $(basename "${out_file}")"
      skipped=$((skipped + 1))
      ep=$((ep + 1))
      continue
    fi

    if [[ -f "${out_file}" ]]; then
      log WARN "already staged, skipping: $(basename "${out_file}")"
      ep=$((ep + 1))
      continue
    fi

    log INFO "encoding title ${index} ($((seconds / 60)) min) -> $(basename "${out_file}")"

    # Encoded to .partial and renamed on success, so an interrupted run leaves
    # no half-file that the skip-if-staged check above would later trust.
    #
    # Settings mirror the seasons already in the library: x264 at DVD
    # resolution with auto-crop, comb detection for interlaced PAL sources, one
    # 5.1 AAC track plus a stereo downmix, all subtitles kept as VobSub,
    # chapter markers.
    #
    # min-keyint pinned to keyint and scenecut off is what makes the GOP a
    # strict grid: on its own, keyint is only an upper bound, and a scene cut
    # would still drop an extra keyframe between two boundaries. See KEYINT
    # above for why Jellyfin needs the grid to be exact.
    if HandBrakeCLI \
        -i "${src}" --title "${index}" \
        -o "${out_file}.partial" \
        --format av_mkv \
        -e x264 --encoder-preset medium --encoder-profile high --encoder-level 4.0 \
        --encopts "keyint=${KEYINT}:min-keyint=${KEYINT}:scenecut=0" \
        -q "${QUALITY}" \
        --comb-detect --decomb \
        --crop-mode auto \
        --audio "${AUDIO_TRACKS}" \
        --aencoder av_aac,av_aac \
        --mixdown 5point1,stereo \
        --ab 384,160 \
        --aname "Surround,Stereo" \
        --all-subtitles \
        --markers \
        </dev/null 2>&1 | grep -viE '^(encoding|scanning): ' ; then
      mv -f "${out_file}.partial" "${out_file}"
      log INFO "done: $(basename "${out_file}") ($(du -h "${out_file}" | cut -f1))"
      encoded=$((encoded + 1))
    else
      log ERROR "encode failed for title ${index}"
      rm -f "${out_file}.partial"
      PROCESS_FAILED=1
    fi

    ep=$((ep + 1))
  done <<<"${EPISODE_TITLES}"

  log INFO "source complete: ${encoded} encoded, ${skipped} already in library"

  # Deliver whatever is staged, not only what this run encoded. A delivery that
  # failed once would otherwise never be retried: the re-run finds the files
  # already staged, encodes nothing, and would skip delivery on a zero count.
  # deliver_season returns early when the directory holds no episodes, and
  # rsync --ignore-existing makes a repeat delivery a cheap no-op.
  if [[ ${DELIVER} -eq 1 ]]; then
    deliver_season "${season}" "${out_dir}" || PROCESS_FAILED=1
  fi

  if [[ ${is_device} -eq 1 && ${NO_EJECT} -eq 0 ]]; then
    eject "${src}" 2>/dev/null && log INFO "disc ejected"
  fi

  return 0
}

# ============================================================================
# Batch mode
# ============================================================================
run_batch() {
  [[ -d "${ISO_DIR}" ]] || { log ERROR "not a directory: ${ISO_DIR}"; exit 1; }

  # Planning reads season and disc from the filename rather than the disc
  # label, so ordering the whole set costs no scans. process_source still
  # checks the real label once it scans, which catches a misnamed image.
  local plan="${TMPDIR_RUN}/plan"
  : > "${plan}"

  local iso base s d unreadable=0
  for iso in "${ISO_DIR}"/*.iso; do
    [[ -e "${iso}" ]] || continue
    base=$(basename "${iso}" .iso)
    s=$(label_season "${base}")
    d=$(label_disc "${base}")
    if [[ -z "${s}" || -z "${d}" ]]; then
      log WARN "cannot read season/disc from the filename, skipping: ${base}"
      unreadable=$((unreadable + 1))
      continue
    fi
    printf '%d\t%d\t%s\n' "$((10#${s}))" "$((10#${d}))" "${iso}" >> "${plan}"
  done

  if [[ ! -s "${plan}" ]]; then
    log ERROR "no usable images in ${ISO_DIR}"
    log ERROR "filenames need a season and a disc, e.g. GOOD_WIFE_S2_D1.iso"
    exit 1
  fi

  sort -k1,1n -k2,2n -o "${plan}" "${plan}"

  local seasons
  seasons=$(cut -f1 "${plan}" | sort -un)

  log INFO "batch: $(wc -l < "${plan}") image(s) across $(wc -w <<<"${seasons}") season(s)"
  [[ ${unreadable} -gt 0 ]] && log WARN "${unreadable} image(s) skipped for unreadable names"

  # Episode numbers come from counting episodes on the preceding discs, which
  # only holds if a season's images are all present and start at disc 1. A
  # partial season has to be told where it starts.
  local season discs first
  for season in ${seasons}; do
    discs=$(awk -F'\t' -v s="${season}" '$1 == s {print $2}' "${plan}" | sort -n | tr '\n' ' ')
    first=${discs%% *}
    if [[ -z "${SEASON_START[${season}]:-}" && "${first}" != "1" ]]; then
      log ERROR "season ${season} starts at disc ${first}, not disc 1: ${discs}"
      log ERROR "episode numbering cannot be derived from an incomplete season"
      log ERROR "pass --season-start ${season}:<first episode on disc ${first}>"
      exit 1
    fi
  done

  local failed=0 next_ep=1 current_season="" abort_season="" disc
  # fd 3 rather than stdin: losing a line here means silently not ripping a
  # disc, which is the kind of failure nobody notices until the season is short.
  while IFS=$'\t' read -r season disc iso <&3; do
    # A failed disc leaves the episode count of that disc unknown, so every
    # later disc in the same season would be misnumbered. Skip the rest of it.
    if [[ "${season}" == "${abort_season}" ]]; then
      log WARN "season ${season} aborted earlier, skipping disc ${disc}"
      continue
    fi

    if [[ "${season}" != "${current_season}" ]]; then
      current_season="${season}"
      next_ep="${SEASON_START[${season}]:-1}"
      echo
      log INFO "=== season ${season}, starting at episode ${next_ep} ==="
    fi

    log INFO "--- disc ${disc}: $(basename "${iso}") ---"
    if process_source "${iso}" "${season}" "${next_ep}"; then
      next_ep=$((next_ep + EPISODES_ON_SOURCE))
      [[ ${PROCESS_FAILED} -eq 1 ]] && failed=1
    else
      log ERROR "disc ${disc} of season ${season} failed; skipping the rest of that season"
      abort_season="${season}"
      failed=1
    fi
  done 3< "${plan}"

  return ${failed}
}

# ============================================================================
# Deliver-only
# ============================================================================
# Pushes every staged season of --show. Needs no disc, no image and no season
# argument: the staging directory names already carry the season.
run_deliver_only() {
  local dir base season count failed=0 found=0

  for dir in "${STAGE}/${SHOW} Season "*; do
    [[ -d "${dir}" ]] || continue
    compgen -G "${dir}/*.mkv" >/dev/null || continue

    base=$(basename "${dir}")
    season=$((10#${base##*Season }))
    count=$(find "${dir}" -maxdepth 1 -name '*.mkv' | wc -l)
    found=1

    if [[ ${DRY_RUN} -eq 1 ]]; then
      log INFO "would deliver season ${season}: ${count} staged file(s) from ${base}"
      find "${dir}" -maxdepth 1 -name '*.mkv' -printf '        %f\n' | sort
      continue
    fi

    log INFO "delivering season ${season}: ${count} staged file(s)"
    deliver_season "${season}" "${dir}" || failed=1
  done

  if [[ ${found} -eq 0 ]]; then
    log ERROR "nothing staged under ${STAGE} for show: ${SHOW}"
    return 1
  fi

  [[ ${DRY_RUN} -eq 1 ]] && log INFO "dry run - nothing delivered"
  return ${failed}
}

# ============================================================================
# Main
# ============================================================================
mkdir -p "${STAGE}"

if [[ ${DELIVER_ONLY} -eq 1 ]]; then
  run_deliver_only
  exit $?
fi

if [[ -n "${ISO_DIR}" ]]; then
  [[ -n "${START_EPISODE}" ]] && log WARN "--start-episode is ignored in batch mode; use --season-start"
  run_batch
  exit $?
fi

# Single source: the drive, or an image on disk.
if [[ ! -b "${DEVICE}" && ! -f "${DEVICE}" ]]; then
  log ERROR "${DEVICE} is neither a block device nor a file"
  exit 1
fi

COUNTER_FILE="${STAGE}/.next-episode-${SHOW// /_}-s${SEASON}"

if [[ -n "${START_EPISODE}" ]]; then
  NEXT_EPISODE="${START_EPISODE}"
elif [[ -f "${COUNTER_FILE}" ]]; then
  NEXT_EPISODE=$(<"${COUNTER_FILE}")
  log INFO "continuing from saved counter: episode ${NEXT_EPISODE}"
else
  NEXT_EPISODE=1
  log WARN "no saved counter, starting at episode 1"
fi

process_source "${DEVICE}" "${SEASON}" "${NEXT_EPISODE}" || exit 1

if [[ ${DRY_RUN} -eq 0 ]]; then
  # Advance over every episode the source accounted for, so the next disc
  # continues correctly even when some episodes were skipped as already held.
  echo "$((NEXT_EPISODE + EPISODES_ON_SOURCE))" > "${COUNTER_FILE}"
  log INFO "next disc will start at episode $((NEXT_EPISODE + EPISODES_ON_SOURCE))"
fi

[[ ${PROCESS_FAILED} -eq 1 ]] && { log ERROR "finished with errors"; exit 1; }
exit 0
