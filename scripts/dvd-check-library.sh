#!/bin/bash

# Ask whether the episodes on a DVD are already in the Jellyfin library.
#
# The companion to scripts/dvd-rip-episodes.sh, for the question that comes
# before ripping: is this disc, out of a stack of them, already in the library?
# Nothing is encoded and nothing is written to the server.
#
# The rip script answers a narrower version of the same question - it knows the
# episode numbers it is about to assign, so it looks them up by name. That only
# works once you know where the disc sits in the season. This script does not
# need to know: it identifies the disc by RUNTIME.
#
# A HandBrake encode of a DVD title keeps that title's runtime, so a library
# episode and the disc title it came from agree to a fraction of a second - on
# The Good Wife S2D1 every title matched its library file within 0.6 s.
#
# One runtime alone proves nothing, though. Episodes of a series are cut to the
# same broadcast slot, so runtimes collide constantly: within a 2 s window,
# seven episodes of season 2 share the runtime of title 7 on that disc, and
# three season-3 episodes will happily "match" a season-2 disc. So the match is
# made on the disc as a WHOLE - the script slides the disc's titles, in disc
# order, over every season of the library and keeps the offset where the run
# lines up best. Four consecutive episodes matching four runtimes in order is
# evidence; one runtime matching somewhere is not.
#
# That also means the report can say which season and which episode numbers the
# disc holds, which is the other half of "which disc is this?".
#
# Runtimes come from the library files' Matroska headers. The first 64 KB of an
# MKV carries the Segment Info, where the duration lives, so a whole season is
# fetched in one ssh call and probed locally - about a second per season,
# rather than reading half a terabyte of video.
#
# Exit status is the answer, for working through a stack of discs:
#
#   0   every episode on the source is already in the library
#   10  at least one is missing
#   1   the check could not be made
#
# Usage: see --help. Start with
#
#   ./scripts/dvd-check-library.sh

set -uo pipefail

# ============================================================================
# Defaults
# ============================================================================
DEVICE="/dev/sr0"
ISO_DIR=""
SEASON=""           # empty means search every season of the show

# The title window that decides which titles are episodes. These MUST agree
# with dvd-rip-episodes.sh, or this script answers a question about a different
# set of titles than the one the rip would encode. That script is the source of
# truth for the window and for the de-duplication below; keep the two in step.
MIN_MINUTES=35
MAX_MINUTES=60

# How far apart a disc title and a library episode may be and still count as
# the same programme, in seconds. DVD runtimes are quantised to whole frames
# and HandBrake carries them across intact, so the real spread is well under a
# second; 2 s is slack, not a guess.
TOLERANCE=2

# Bytes of each library file to fetch for the duration probe. 16 KB was enough
# for every file tested; 64 KB is margin for a header carrying more subtitle
# tracks or tags. Too small and ffprobe reports "File ended prematurely".
HEADER_BYTES=65536

VERBOSE=0

# The library on the NFS server. REMOTE_BASE is one show, matching
# dvd-rip-episodes.sh - override it with --remote-base for another.
REMOTE_HOST="nfs-server@nfs-server.int.sebastianyue.de"
REMOTE_KEY="${HOME}/.ssh/id_ed25519_nfs-server"
REMOTE_BASE="/kubernetes/jellyfin/media/Shows/The Good Wife (2009) [tvdbid-95451]"

# Library episodes, filled by load_library(). Durations are milliseconds so
# they compare as integers.
declare -a LIB_FILE=() LIB_MS=()
declare -A LIB_INDEX=()      # "season:episode" -> position in LIB_FILE/LIB_MS
declare -A SEASON_MAX_EP=()  # season -> highest episode number held
LIB_SEASONS=""
LIBRARY_LOADED=0

TMPDIR_RUN=$(mktemp -d)
trap 'rm -rf "${TMPDIR_RUN}"' EXIT

log() {
  local level="$1"; shift
  printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${level}" "$*"
}

usage() {
  cat <<'EOF'
Usage: dvd-check-library.sh [options]

Reports whether the episodes on a DVD are already in the Jellyfin library,
identifying the disc by the runtimes of its titles rather than by episode
number. Read-only: nothing is encoded and nothing is written to the server.

Source (pick one):
  --device PATH        optical device or a .iso on disk (default /dev/sr0)
  --iso-dir DIR        check every *.iso in DIR

Library:
  --season N           compare against this season only
  --all-seasons        compare against every season of the show (the default)
  --remote-base PATH   show directory on the NFS server
  --tolerance N        seconds two runtimes may differ and still match
                       (default 2)

Selection:
  --min-minutes N      shortest title treated as an episode (default 35)
  --max-minutes N      longest title treated as an episode (default 60)

Other:
  --header-bytes N     bytes of each library file to probe (default 65536)
  -v, --verbose        also show the runtimes the match was made on
  -h, --help           this text

Exit status: 0 every episode present, 10 something missing, 1 check failed.
EOF
}

# ============================================================================
# Argument parsing
# ============================================================================
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)       DEVICE="$2"; shift 2 ;;
    --iso-dir)      ISO_DIR="$2"; shift 2 ;;
    --season)       SEASON="$2"; shift 2 ;;
    --all-seasons)  SEASON=""; shift ;;
    --remote-base)  REMOTE_BASE="$2"; shift 2 ;;
    --tolerance)    TOLERANCE="$2"; shift 2 ;;
    --min-minutes)  MIN_MINUTES="$2"; shift 2 ;;
    --max-minutes)  MAX_MINUTES="$2"; shift 2 ;;
    --header-bytes) HEADER_BYTES="$2"; shift 2 ;;
    -v|--verbose)   VERBOSE=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              log ERROR "unknown argument: $1"; usage; exit 1 ;;
  esac
done

for tool in HandBrakeCLI jq ffprobe; do
  command -v "${tool}" >/dev/null || { log ERROR "${tool} is not installed"; exit 1; }
done

TOLERANCE_MS=$((TOLERANCE * 1000))

# ============================================================================
# Label parsing
# ============================================================================
# Same two helpers as dvd-rip-episodes.sh: box sets stamp season and disc into
# the volume label (GOOD_WIFE_S1_D1) and archived images are named after it.
# Used only to caption the report and to cross-check the runtime match - the
# match itself never trusts the label, which is the point of this script.
label_season() {
  grep -oiE '(^|[^a-z0-9])s(eason)?_?0*[0-9]{1,2}([^0-9]|$)' <<<"$1" \
    | grep -oE '[0-9]{1,2}' | head -1
}

label_disc() {
  grep -oiE '(^|[^a-z0-9])d(isc|isk)?_?0*[0-9]{1,2}([^0-9]|$)' <<<"$1" \
    | grep -oE '[0-9]{1,2}' | head -1
}

# ============================================================================
# Library
# ============================================================================
# Runs on the NFS server, once per season. It streams the first HEADER_BYTES of
# every episode file base64-encoded, so one round trip carries a whole season
# and ffprobe runs here - the server has no ffprobe, and with two cores it
# would be a poor place to run one.
#
# Only .mkv is probed, which is what dvd-rip-episodes.sh produces. The trick
# does not generalise: an MP4 keeps its duration in the moov atom, which sits
# at the END of the file unless it was written faststart, so a fixed-size read
# from the front would find nothing and quietly report the episode missing.
remote_probe_script() {
  cat <<'EOF'
set -u
dir="$1"; bytes="$2"
sudo find "${dir}" -maxdepth 1 -name '*.mkv' -printf '%f\n' | sort | while IFS= read -r f; do
  printf '==HDR %s\n' "${f}"
  sudo dd if="${dir}/${f}" bs="${bytes}" count=1 status=none | base64 -w0
  printf '\n'
done
EOF
}

# Single-quote a string for the remote shell.
squote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

# Season numbers are stripped of their leading zero here rather than at the
# point of use: "Season 08" would otherwise reach printf '%02d' as 08, which is
# not a valid octal number and aborts the report.
remote_seasons() {
  ssh -n -i "${REMOTE_KEY}" -o BatchMode=yes -o ConnectTimeout=15 "${REMOTE_HOST}" \
    "sudo find $(squote "${REMOTE_BASE}") -mindepth 1 -maxdepth 1 -type d -printf '%f\n'" \
    2>/dev/null | grep -oE '[0-9]{1,3}$' | sort -un | awk '{ print $1 + 0 }'
}

load_season() {
  local season="$1"
  local season_dir remote_dir raw rc count=0
  season_dir=$(printf 'Season %02d' "${season}")
  remote_dir="${REMOTE_BASE}/${season_dir}"
  raw="${TMPDIR_RUN}/lib-${season}.b64"

  # ssh reads the probe script from stdin, so this must never sit inside a loop
  # that is itself reading stdin - the callers use a spare fd for exactly that
  # reason. Same trap as the </dev/null redirects in dvd-rip-episodes.sh.
  remote_probe_script | ssh -i "${REMOTE_KEY}" -o BatchMode=yes -o ConnectTimeout=15 \
    "${REMOTE_HOST}" "bash -s -- $(squote "${remote_dir}") ${HEADER_BYTES}" \
    >"${raw}" 2>/dev/null
  rc=$?

  if [[ ${rc} -ne 0 ]]; then
    log ERROR "could not read ${season_dir} from ${REMOTE_HOST}"
    return 1
  fi

  local line name b64 blob duration ms episode
  blob="${TMPDIR_RUN}/header.mkv"

  while IFS= read -r line <&4; do
    [[ "${line}" == '==HDR '* ]] || continue
    name="${line#==HDR }"
    IFS= read -r b64 <&4 || break
    [[ -n "${b64}" ]] || { log WARN "empty header for ${name}, skipping"; continue; }

    base64 -d <<<"${b64}" >"${blob}" 2>/dev/null || continue

    # A truncated Matroska file still yields the container duration - it is
    # written in the Segment Info near the start. ffprobe's complaints about
    # the missing remainder go to stderr and are discarded.
    duration=$(ffprobe -v error -show_entries format=duration \
      -of default=nw=1:nk=1 "${blob}" 2>/dev/null)
    if [[ -z "${duration}" || "${duration}" == "N/A" ]]; then
      log WARN "no duration in the header of ${name}; try a larger --header-bytes"
      continue
    fi

    # Matching is by episode NUMBER within a season, so a file whose name
    # carries no SxxExx is unusable here - and is also invisible to Jellyfin,
    # so it is worth saying rather than skipping quietly.
    episode=$(grep -oiE 'e[0-9]{1,3}' <<<"${name}" | head -1 | tr -dc '0-9')
    if [[ -z "${episode}" ]]; then
      log WARN "no episode number in the filename, ignoring: ${name}"
      continue
    fi
    episode=$((10#${episode}))

    ms=$(awk -v d="${duration}" 'BEGIN { printf "%d", d * 1000 }')

    LIB_FILE+=("${name}")
    LIB_MS+=("${ms}")
    LIB_INDEX["${season}:${episode}"]=$((${#LIB_FILE[@]} - 1))
    [[ ${episode} -gt ${SEASON_MAX_EP[${season}]:-0} ]] && SEASON_MAX_EP[${season}]=${episode}
    count=$((count + 1))
  done 4<"${raw}"

  if [[ ${count} -eq 0 ]]; then
    log WARN "season ${season}: no usable episodes"
    return 0
  fi

  LIB_SEASONS+="${season} "
  log INFO "season ${season}: ${count} episode(s), up to E$(printf '%02d' "${SEASON_MAX_EP[${season}]}")"
  return 0
}

load_library() {
  [[ ${LIBRARY_LOADED} -eq 1 ]] && return 0

  local seasons
  if [[ -n "${SEASON}" ]]; then
    seasons="$((10#${SEASON}))"
  else
    seasons=$(remote_seasons)
    if [[ -z "${seasons}" ]]; then
      log ERROR "no 'Season NN' directories under ${REMOTE_BASE} on ${REMOTE_HOST}"
      log ERROR "check the connection, or point --remote-base at the right show"
      log ERROR "note that shows filed flat, with the episodes straight in the"
      log ERROR "show directory, are not laid out the way this check expects"
      return 1
    fi
  fi

  log INFO "reading the library on ${REMOTE_HOST}"

  local season
  while read -r season <&3; do
    load_season "${season}" || return 1
  done 3<<<"${seasons}"

  if [[ ${#LIB_MS[@]} -eq 0 ]]; then
    log ERROR "the library holds no episodes to compare against"
    return 1
  fi

  LIBRARY_LOADED=1
  log INFO "library: ${#LIB_MS[@]} episode(s) across $(wc -w <<<"${LIB_SEASONS}") season(s)"
  return 0
}

# ============================================================================
# Scan
# ============================================================================
# Fills SCAN_JSON, DISC_NAME, TITLE_COUNT, DISC_TITLE[] and DISC_SEC[].
# Deliberately the same filter as dvd-rip-episodes.sh, including the
# chapter-duration fingerprint that drops alternate-angle duplicates: this must
# see exactly the titles the rip would encode, or "already in the library"
# answers the wrong question.
scan_source() {
  local src="$1"

  log INFO "scanning ${src}"

  # </dev/null because HandBrake reads stdin and this runs inside a loop.
  SCAN_JSON=$(HandBrakeCLI --json --scan -i "${src}" --title 0 \
      </dev/null 2>/dev/null \
    | sed -n '/^JSON Title Set:/,$p' | sed '1s/^JSON Title Set: *//')

  if [[ -z "${SCAN_JSON}" ]] || ! jq -e . >/dev/null 2>&1 <<<"${SCAN_JSON}"; then
    log ERROR "could not read a title list from ${src}"
    log ERROR "is a DVD inserted, and is libdvdcss installed for a CSS-protected source?"
    return 1
  fi

  DISC_NAME=$(jq -r '.TitleList[0].Name // "unknown"' <<<"${SCAN_JSON}")
  TITLE_COUNT=$(jq '.TitleList | length' <<<"${SCAN_JSON}")

  local all_titles episode_titles
  all_titles=$(jq -r '
    .TitleList[]
    | [ .Index,
        (.Duration.Hours * 3600 + .Duration.Minutes * 60 + .Duration.Seconds),
        ( [ .ChapterList[]
            | .Duration.Hours * 3600 + .Duration.Minutes * 60 + .Duration.Seconds
          ] | join(",") )
      ] | @tsv' <<<"${SCAN_JSON}")

  episode_titles=$(
    awk -F'\t' -v lo="$((MIN_MINUTES * 60))" -v hi="$((MAX_MINUTES * 60))" '
      $2 >= lo && $2 <= hi {
        key = ($3 == "" ? "index:" $1 : $3)
        if (!(key in seen)) { seen[key] = 1; print $1 "\t" $2 }
      }' <<<"${all_titles}"
  )

  if [[ -z "${episode_titles}" ]]; then
    log ERROR "no title between ${MIN_MINUTES} and ${MAX_MINUTES} minutes on ${src}"
    log ERROR "all titles on this source, as index/seconds:"
    cut -f1,2 <<<"${all_titles}" >&2
    return 1
  fi

  # Title order is disc order, which is what the placement search slides over
  # the library, and is the same assumption dvd-rip-episodes.sh numbers by.
  DISC_TITLE=()
  DISC_SEC=()
  local index seconds
  while IFS=$'\t' read -r index seconds; do
    DISC_TITLE+=("${index}")
    DISC_SEC+=("${seconds}")
  done <<<"${episode_titles}"

  return 0
}

# ============================================================================
# Placement
# ============================================================================
# Slides the disc's titles, in disc order, over every candidate season and
# starting episode, and keeps the offset that lines up best.
#
# Per position: a library episode whose runtime agrees is a match, one whose
# runtime disagrees is a mismatch, and an episode the library does not hold at
# all is neither. Offsets are ranked by matches minus mismatches - the negative
# term is what makes the answer specific, since a wrong offset usually lands on
# episodes that exist but have different runtimes.
#
# An offset is only ACCEPTED if at least half the disc's titles matched AND the
# matches outnumber the mismatches. One runtime agreeing somewhere is not
# evidence: episodes of a series are cut to the same broadcast slot, so within
# a 2 s window a single title will find a partner in almost any season. Both
# bars are load-bearing - a season-2 disc held against season 3 alone matches
# two of four episodes on runtime, and it is the second bar that throws that
# out.
#
# The rule is deliberately biased towards reporting an episode MISSING when the
# evidence is thin. Being wrong that way costs a re-scan, and the rip script
# then skips the episode by name anyway; being wrong the other way means not
# ripping an episode that is genuinely absent, which is the failure this whole
# pair of scripts exists to avoid.
#
# Sets BEST_SEASON, BEST_START, BEST_SCORE, BEST_MATCHES and BEST_TIES.
find_placement() {
  local n=${#DISC_SEC[@]}
  local need=$(( (n + 1) / 2 ))

  BEST_SEASON=-1
  BEST_START=-1
  BEST_SCORE=0
  BEST_MATCHES=0
  BEST_TIES=0

  local season start i ep idx score matches want diff max_start
  for season in ${LIB_SEASONS}; do
    # Letting the run start anywhere up to the last episode lets a disc hang
    # off the end of what the library holds - the tail positions simply count
    # as absent rather than being unreachable.
    max_start=${SEASON_MAX_EP[${season}]}
    for ((start = 1; start <= max_start; start++)); do
      score=0
      matches=0
      for ((i = 0; i < n; i++)); do
        ep=$((start + i))
        idx=${LIB_INDEX["${season}:${ep}"]:-}
        [[ -z "${idx}" ]] && continue
        want=$((DISC_SEC[i] * 1000))
        diff=$((LIB_MS[idx] - want))
        [[ ${diff} -lt 0 ]] && diff=$((-diff))
        if [[ ${diff} -le ${TOLERANCE_MS} ]]; then
          matches=$((matches + 1))
          score=$((score + 1))
        else
          score=$((score - 1))
        fi
      done

      # Two independent bars, and an offset has to clear both. At least half
      # the disc must match, so a lone coincidental runtime cannot carry a
      # placement; and matches must outnumber mismatches, so an offset landing
      # on episodes the library holds at other lengths is rejected rather than
      # half-accepted. Episodes the library simply does not have count for
      # neither side, which is what lets a part-filled season still be
      # recognised from the episodes it does hold.
      [[ ${matches} -lt ${need} ]] && continue
      [[ ${score} -le 0 ]] && continue

      if [[ ${BEST_SEASON} -eq -1 || ${score} -gt ${BEST_SCORE} ]]; then
        BEST_SCORE=${score}
        BEST_MATCHES=${matches}
        BEST_SEASON=${season}
        BEST_START=${start}
        BEST_TIES=1
      elif [[ ${score} -eq ${BEST_SCORE} ]]; then
        BEST_TIES=$((BEST_TIES + 1))
      fi
    done
  done
}

# ============================================================================
# Check one source
# ============================================================================
# Sets SOURCE_TOTAL and SOURCE_MISSING for the caller's tally.
check_source() {
  local src="$1"

  SOURCE_TOTAL=0
  SOURCE_MISSING=0

  scan_source "${src}" || return 1

  SOURCE_TOTAL=${#DISC_SEC[@]}

  local label_s label_d caption=""
  label_s=$(label_season "${DISC_NAME}")
  label_d=$(label_disc "${DISC_NAME}")
  [[ -n "${label_s}" ]] && caption=" - label says season ${label_s}"
  [[ -n "${label_d}" ]] && caption="${caption}, disc ${label_d}"

  echo
  log INFO "source: ${DISC_NAME} (${TITLE_COUNT} titles, ${SOURCE_TOTAL} of them episodes)${caption}"

  find_placement

  # No offset scored above zero: nothing in the library lines up with this
  # disc at all. Reporting every title as missing is the honest answer, and is
  # also the answer that matters - the whole disc needs ripping.
  if [[ ${BEST_SEASON} -eq -1 ]]; then
    local i
    for ((i = 0; i < SOURCE_TOTAL; i++)); do
      printf '        title %-3s %2d:%02d  ->  MISSING\n' \
        "${DISC_TITLE[i]}" "$((DISC_SEC[i] / 60))" "$((DISC_SEC[i] % 60))"
    done
    SOURCE_MISSING=${SOURCE_TOTAL}
    echo
    log WARN "no run of episodes in the library lines up with this source"
    log WARN "treating all ${SOURCE_TOTAL} episode(s) as missing"
    [[ -n "${label_s}" ]] && \
      log INFO "to rip it: ./scripts/dvd-rip-episodes.sh --season ${label_s} --deliver"
    return 0
  fi

  local i ep idx want diff delta present=0
  for ((i = 0; i < SOURCE_TOTAL; i++)); do
    ep=$((BEST_START + i))
    idx=${LIB_INDEX["${BEST_SEASON}:${ep}"]:-}

    if [[ -z "${idx}" ]]; then
      printf '        title %-3s %2d:%02d  ->  MISSING  (would be S%02dE%02d)\n' \
        "${DISC_TITLE[i]}" "$((DISC_SEC[i] / 60))" "$((DISC_SEC[i] % 60))" \
        "${BEST_SEASON}" "${ep}"
      SOURCE_MISSING=$((SOURCE_MISSING + 1))
      continue
    fi

    want=$((DISC_SEC[i] * 1000))
    diff=$((LIB_MS[idx] - want))
    [[ ${diff} -lt 0 ]] && diff=$((-diff))
    delta=$(awk -v d="${diff}" 'BEGIN { printf "%.1f", d / 1000 }')

    if [[ ${diff} -le ${TOLERANCE_MS} ]]; then
      printf '        title %-3s %2d:%02d  ->  present: %s  (%ss apart)\n' \
        "${DISC_TITLE[i]}" "$((DISC_SEC[i] / 60))" "$((DISC_SEC[i] % 60))" \
        "${LIB_FILE[idx]}" "${delta}"
      present=$((present + 1))
    else
      # The slot is taken by a file of a different length. Either the disc is
      # not what the placement thinks, or the library file under that number is
      # the wrong programme - which is exactly the misfiling the rip script's
      # season check exists to prevent, so do not call it present.
      printf '        title %-3s %2d:%02d  ->  MISMATCH: %s is %ss longer/shorter\n' \
        "${DISC_TITLE[i]}" "$((DISC_SEC[i] / 60))" "$((DISC_SEC[i] % 60))" \
        "${LIB_FILE[idx]}" "${delta}"
      SOURCE_MISSING=$((SOURCE_MISSING + 1))
    fi
  done

  echo
  log INFO "best match: season ${BEST_SEASON}, episodes ${BEST_START}-$((BEST_START + SOURCE_TOTAL - 1)) (${BEST_MATCHES} of ${SOURCE_TOTAL} titles matched)"

  if [[ ${VERBOSE} -eq 1 ]]; then
    local j
    for ((j = 0; j < SOURCE_TOTAL; j++)); do
      printf '        title %-3s = %ss\n' "${DISC_TITLE[j]}" "${DISC_SEC[j]}"
    done
  fi

  # A tie means two offsets explain the disc equally well, so the episode
  # numbers above are a guess. The present/missing count still holds.
  [[ ${BEST_TIES} -gt 1 ]] && \
    log WARN "${BEST_TIES} offsets score the same; the episode numbers above are not certain"

  # The label is not trusted for matching, but disagreeing with it is a strong
  # hint that something is off - a mislabelled image, or a match found in the
  # wrong season because the right one is not in the library yet.
  if [[ -n "${label_s}" && $((10#${label_s})) -ne ${BEST_SEASON} ]]; then
    log WARN "the label says season ${label_s} but the runtimes match season ${BEST_SEASON}"
  fi

  if [[ ${SOURCE_MISSING} -eq 0 ]]; then
    log INFO "all ${SOURCE_TOTAL} episode(s) are already in the library"
  else
    log WARN "${SOURCE_MISSING} of ${SOURCE_TOTAL} episode(s) are NOT in the library"
    log INFO "to rip it: ./scripts/dvd-rip-episodes.sh --season ${BEST_SEASON} --start-episode ${BEST_START} --deliver"
  fi

  return 0
}

# ============================================================================
# Main
# ============================================================================
load_library || exit 1

FAILED=0
TOTAL=0
MISSING=0

if [[ -n "${ISO_DIR}" ]]; then
  [[ -d "${ISO_DIR}" ]] || { log ERROR "not a directory: ${ISO_DIR}"; exit 1; }

  ISO_LIST="${TMPDIR_RUN}/isos"
  find "${ISO_DIR}" -maxdepth 1 -name '*.iso' | sort >"${ISO_LIST}"
  [[ -s "${ISO_LIST}" ]] || { log ERROR "no images in ${ISO_DIR}"; exit 1; }

  log INFO "checking $(wc -l <"${ISO_LIST}") image(s) in ${ISO_DIR}"

  # fd 3: check_source runs HandBrake, which reads stdin.
  while IFS= read -r iso <&3; do
    if check_source "${iso}"; then
      TOTAL=$((TOTAL + SOURCE_TOTAL))
      MISSING=$((MISSING + SOURCE_MISSING))
    else
      FAILED=1
    fi
  done 3<"${ISO_LIST}"

  echo
  log INFO "=== ${MISSING} of ${TOTAL} episode(s) in ${ISO_DIR} are missing from the library ==="
else
  if [[ ! -b "${DEVICE}" && ! -f "${DEVICE}" ]]; then
    log ERROR "${DEVICE} is neither a block device nor a file"
    log ERROR "insert a disc, or pass --device with an image"
    exit 1
  fi

  check_source "${DEVICE}" || FAILED=1
  TOTAL=${SOURCE_TOTAL}
  MISSING=${SOURCE_MISSING}
fi

[[ ${FAILED} -eq 1 ]] && { log ERROR "the check could not be completed"; exit 1; }
[[ ${MISSING} -gt 0 ]] && exit 10
exit 0
