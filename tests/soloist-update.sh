#!/bin/bash
# Checks roles/audio/soloist/files/soloist-update.sh: a newer build replaces the
# old one, anything doubtful leaves it in place, and music is never interrupted.
# Uses stub builds, a stub systemctl and a web server on localhost. Needs python3.
#
#   bash tests/soloist-update.sh
set -euo pipefail

script=$(cd "$(dirname "$0")/.." && pwd)/roles/audio/soloist/files/soloist-update.sh
work=$(mktemp -d)
server=
trap '[ -z "$server" ] || kill "$server" 2>/dev/null || true; rm -rf "$work"' EXIT
passed=0
total=0
case_ok=1

ok() { # <description> <command...>
  local what=$1
  shift
  "$@" >/dev/null 2>&1 || { case_ok=0; echo "FAIL $case_name: $what"; }
}
no() { ! "$@"; }

# A web server that sends an ETag like Spotify's, and logs every request.
mkdir "$work/www"
cat >"$work/server.py" <<'PY'
import hashlib, http.server, os, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def end_headers(self):
        path = self.translate_path(self.path)
        if os.path.isfile(path):
            self.send_header("ETag", '"%s"' % hashlib.md5(open(path, "rb").read()).hexdigest())
        super().end_headers()
    def log_message(self, *args):
        with open(sys.argv[2], "a") as log:
            log.write(self.command + "\n")
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), lambda *a: Handler(*a, directory=sys.argv[1]))
open(sys.argv[3], "w").write(str(server.server_address[1]))
server.serve_forever()
PY
python3 "$work/server.py" "$work/www" "$work/requests" "$work/port" &
server=$!
for ((i = 0; i < 50; i++)); do [ -s "$work/port" ] && break; sleep 0.1; done
port=$(cat "$work/port")

mkdir "$work/bin"
cat >"$work/bin/systemctl" <<'SH'
#!/bin/bash
case "$1" in
  is-enabled) [ "$(cat "$STUB/enabled")" = yes ] ;;
  is-failed) [ "$(cat "$STUB/unit")" = failed ] ;;
  is-active) [ "$(cat "$STUB/unit")" = active ] ;;
  *) echo "$*" >>"$STUB/systemctl.log"
     if [ "$1" = restart ]; then echo active >"$STUB/unit"; fi ;;
esac
SH
chmod +x "$work/bin/systemctl"

build() { # <file> <build time> [exit status of --version]
  cat >"$1" <<SH
#!/bin/bash
case "\$1" in
  --version) [ "${3:-0}" = 0 ] || exit "${3:-0}"
             echo "soloist 2.1.1.16 build $2 (20261225) (gabc) (linux/arm64)" ;;
  ctl) state=\$(cat "$t/player"); [ "\$state" != none ] || exit 3
       printf '{\n  "status": "%s",\n  "track": {"status": "playing"}\n}\n' "\$state" ;;
esac
SH
  chmod 0555 "$1"
}
publish() { # <build time> [exit status of --version]
  rm -rf "$work/pack"
  mkdir "$work/pack"
  build "$work/pack/soloist" "$@"
  echo changes >"$work/pack/CHANGELOG.md"
  tar -czf "$work/www/soloist.tar.gz" -C "$work/pack" CHANGELOG.md soloist
}
setup() { # <name> [installed build time]
  finish
  case_name=$1
  total=$((total + 1))
  t=$(mktemp -d "$work/case.XXXX")
  mkdir "$t/bin" "$t/state"
  echo yes >"$t/enabled"
  echo active >"$t/unit"
  echo idle >"$t/player"
  : >"$t/systemctl.log"
  : >"$work/requests"
  [ $# -lt 2 ] || { build "$t/bin/soloist" "$2"; cp "$t/bin/soloist" "$t/before"; }
}
finish() {
  [ "$total" = 0 ] || [ "$case_ok" = 0 ] || passed=$((passed + 1))
  case_ok=1
}
run() {
  status=0
  STUB=$t PATH=$work/bin:$PATH SOLOIST_URL="http://127.0.0.1:$port/${file:-soloist.tar.gz}" \
    SOLOIST_PROTO='=http' SOLOIST_BIN=$t/bin/soloist SOLOIST_STATE=$t/state SOLOIST_DATA=$t/data \
    SOLOIST_PENDING=$t/pending SOLOIST_RUN='' bash "$script" >"$t/log" 2>&1 || status=$?
}
restarts() { test "$(grep -cx 'restart soloist.service' "$t/systemctl.log")" = "$1"; }
installed() { "$t/bin/soloist" --version | grep -q "build $1 "; }
unchanged() { cmp "$t/before" "$t/bin/soloist"; }
clean() { test "$(ls -A "$t/bin")" = soloist; }

setup "1 first install"
echo no >"$t/enabled"
publish 1000
run
ok "exit status 0" test "$status" = 0
ok "build installed" installed 1000
ok "mode 0755" test "$(stat -c %a "$t/bin/soloist" 2>/dev/null)" = 755
ok "no restart" restarts 0
ok "no temporary files left" clean

setup "2 newer build, idle" 1000
publish 2000
run
ok "exit status 0" test "$status" = 0
ok "build installed" installed 2000
ok "one restart" restarts 1
ok "nothing pending" test ! -e "$t/pending"

setup "3 newer build while music plays" 1000
publish 2000
echo playing >"$t/player"
run
ok "exit status 0" test "$status" = 0
ok "build installed" installed 2000
ok "music not interrupted" restarts 0
ok "restart pending" test -e "$t/pending"
echo idle >"$t/player"
run
ok "restarted once idle" restarts 1
ok "nothing pending" test ! -e "$t/pending"
run
ok "no further restart" restarts 1

setup "4 broken download" 1000
publish 2000
head -c 150 "$work/www/soloist.tar.gz" >"$work/www/short.tar.gz"
for file in short.tar.gz missing.tar.gz; do
  run
  ok "$file: exit status 1" test "$status" = 1
  ok "$file: old build kept" unchanged
  ok "$file: no ETag saved" test ! -e "$t/state/etag"
  ok "$file: no restart" restarts 0
  ok "$file: no temporary files left" clean
done
file=

setup "5 unusable or older build" 2000
publish 3000 1
run
ok "unusable: exit status 1" test "$status" = 1
ok "unusable: old build kept" unchanged
ok "unusable: no ETag saved" test ! -e "$t/state/etag"
publish 1000
run
ok "older: exit status 0" test "$status" = 0
ok "older: old build kept" unchanged
ok "no restart" restarts 0

setup "6 unit failed on an expired build" 2000
publish 2000
echo failed >"$t/unit"
run
ok "exit status 0" test "$status" = 0
ok "one restart" restarts 1

setup "7 nothing new" 1000
publish 2000
run
: >"$work/requests"
: >"$t/systemctl.log"
run
ok "exit status 0" test "$status" = 0
ok "asked for the ETag only" test "$(cat "$work/requests")" = HEAD
ok "no restart" restarts 0

finish
echo "$passed of $total cases passed"
[ "$passed" = "$total" ]
