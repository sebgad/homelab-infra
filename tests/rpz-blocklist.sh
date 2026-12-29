#!/bin/bash
# Checks the DNS blocklist updater, playbooks/dns_servers/templates/
# update-rpz-blocklist.sh.j2: it may only load a complete list that does nothing
# but block. Stand-ins for curl, chown and rndc; named-checkzone is real. Needs
# ansible and bind.
#
#   bash tests/rpz-blocklist.sh [<real list to check as well>]
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

ANSIBLE_LOCALHOST_WARNING=False ansible localhost -c local -m ansible.builtin.template \
  -a "src=playbooks/dns_servers/templates/update-rpz-blocklist.sh.j2 dest=$work/update mode=0755" \
  -e "dns_adblock_list_url=https://list.test/ dns_adblock_min_entries=3" >/dev/null </dev/null

mkdir "$work/bin"
cat >"$work/bin/curl" <<'C'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = -o ] && cp "$LIST" "$2"; shift; done
C
printf '#!/bin/sh\n' | tee "$work/bin/chown" >"$work/bin/rndc"
chmod +x "$work"/bin/*

head='$TTL 3600\n@ SOA localhost. root.localhost. 1 3600 600 86400 3600\n  NS localhost.\n'
good='ads.test CNAME .\n*.ads.test CNAME .\ntrack.test CNAME .\n'
echo "secret.test A 192.0.2.1" >"$work/local-file"
passed=0; total=0

check() { # <description> <loaded|kept> <list file>
  local dir got=kept
  dir=$(mktemp -d -p "$work"); total=$((total + 1))
  echo old >"$dir/list"
  LIST=$3 RPZ_DEST=$dir/list PATH=$work/bin:$PATH "$work/update" >"$dir.log" 2>&1 || true
  [ "$(head -c 3 "$dir/list")" = old ] || got=loaded
  if [ "$got" = "$2" ] && [ "$(ls "$dir")" = list ]; then passed=$((passed + 1)); else
    echo "FAIL $1: $got, files: $(ls "$dir" | xargs)"; head -5 "$dir.log"
  fi
}
list() { printf "$head$good$1" >"$work/$total.zone"; echo "$work/$total.zone"; }

check "only blocks" loaded "$(list '')"
check "an address of its own" kept "$(list 'bank.test A 192.0.2.1\n')"
check "an IPv6 address" kept "$(list 'bank.test AAAA 2001:db8::1\n')"
check "another name" kept "$(list 'bank.test CNAME evil.test.\n')"
check "another name in lower case, with tabs" kept "$(list 'bank.test\t60\tin\tcname\tevil.test.\n')"
check "a name relative to the zone" kept "$(list 'bank.test CNAME evil\n')"
check "an exception" kept "$(list 'evil.test CNAME rpz-passthru.\n')"
check "generated records" kept "$(list '$GENERATE 1-3 bank$.test A 192.0.2.$\n')"
check "an included file" kept "$(list "\$INCLUDE $work/local-file\n")"
printf "${head}ads.test CNAME .\n" >"$work/short"
check "cut off" kept "$work/short"
echo "<html>not found</html>" >"$work/html"
check "not a list" kept "$work/html"
[ $# = 0 ] || check "the real list" loaded "$1"

echo "$passed of $total passed"
[ "$passed" = "$total" ]
