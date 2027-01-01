#!/usr/bin/env bash
# Builds the one-page recovery sheet in RAM, prints it, then removes the sheet,
# the temporary files and the CUPS spool copy, also on failure or Ctrl-C.
#
# The sheet holds secrets in plain text. See playbooks/recovery/recovery-sheet.yml.
#
#   ./scripts/print-recovery-sheet.sh [--ask]
#
# The vault password comes from the YubiKey (scripts/vault-password.sh). With
# --ask it is typed in instead.

set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")/.."

VAULT_ARGS=(--vault-password-file scripts/vault-password.sh)
case "${1:-}" in
    "") [[ -e inventories/vault-password.age ]] || VAULT_ARGS=(--ask-vault-password) ;;
    --ask) VAULT_ARGS=(--ask-vault-password) ;;
    *) echo "usage: $0 [--ask]" >&2; exit 2 ;;
esac

SHEET=/dev/shm/recovery-sheet.txt
ANSIBLE_TMP=$(mktemp -d -p /dev/shm ansible-tmp.XXXXXX)
JOB=""

cleanup() {
    if [[ -n "$JOB" ]]; then
        echo "Removing the print job from the CUPS spool."
        sudo cancel -x "$JOB" || echo "WARNING: could not purge job $JOB; run: sudo cancel -x $JOB" >&2
    fi
    [[ -e "$SHEET" ]] && shred -u "$SHEET"
    rm -rf "$ANSIBLE_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

ANSIBLE_LOCAL_TEMP="$ANSIBLE_TMP" uv run ansible-playbook \
    -i inventories/production/hosts.ini \
    playbooks/recovery/recovery-sheet.yml "${VAULT_ARGS[@]}"

read -rp "Send the sheet to the default printer? [y/N] " answer
if [[ "$answer" != [yY] ]]; then
    echo "Not printed. The sheet is being removed."
    exit 0
fi

# lp's message is translated, so force English to parse the job id out of it.
JOB=$(LC_ALL=C lp -t notes -o cpi=12 -o lpi=7 -o page-left=36 -o page-right=36 "$SHEET" \
    | sed -n 's/^request id is \([^ ]*\).*/\1/p')
if [[ -z "$JOB" ]]; then
    echo "error: could not read the print job id; check lpstat -o for a queued job." >&2
    exit 1
fi

echo "Waiting for $JOB to finish. Ctrl-C cancels the job and cleans up."
while lpstat -o | grep -q "^$JOB "; do
    sleep 2
done
echo "Printed."
