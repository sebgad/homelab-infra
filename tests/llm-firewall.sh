#!/bin/bash
# Checks playbooks/ollama/templates/llm-firewall.nft.j2: podman-server and the
# desktop itself reach the LLM API, other machines do not. Loads the real rules in
# a network namespace of its own. Needs ansible, nft, python3 and unprivileged user
# namespaces.
#
#   bash tests/llm-firewall.sh
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "${1:-}" != inside ]; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  ANSIBLE_LOCALHOST_WARNING=False ansible localhost -c local -m ansible.builtin.template \
    -a "src=playbooks/ollama/templates/llm-firewall.nft.j2 dest=$work/rules.nft" \
    -e "podman_server_lan_address=10.9.0.200 llm_port=11434" >/dev/null </dev/null
  unshare --user --map-root-user --net bash "$0" inside "$work/rules.nft"
  exit
fi

# This namespace is the desktop, the one of $lan everything else on the LAN.
unshare --net sleep 60 & lan=$!
python3 - <<'P' &
import socket, threading
def serve(family, address, port):
    s = socket.socket(family); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if family == socket.AF_INET6: s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    s.bind((address, port)); s.listen()
    while True: s.accept()[0].close()
for port in 11434, 8002:
    for family, address in (socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::"):
        threading.Thread(target=serve, args=(family, address, port)).start()
P
server=$!
trap 'kill -9 $lan $server 2>/dev/null' EXIT
until [ "$(readlink /proc/$lan/ns/net)" != "$(readlink /proc/self/ns/net)" ]; do sleep 0.05; done
ip link set lo up
ip link add desk type veth peer name lan netns $lan
ip addr add 10.9.0.199/24 dev desk; ip addr add fd09::199/64 dev desk nodad; ip link set desk up
on_lan() { nsenter --net=/proc/$lan/ns/net "$@"; }
on_lan ip addr add 10.9.0.200/24 dev lan; on_lan ip addr add 10.9.0.50/24 dev lan
on_lan ip addr add fd09::50/64 dev lan nodad; on_lan ip link set lan up

passed=0; total=0
check() { # <description> <open|closed> <from> <to> <port> [command prefix]
  local got
  total=$((total + 1))
  got=$("${@:6}" python3 -c 'import socket, sys
try: socket.create_connection((sys.argv[2], int(sys.argv[3])), 3, (sys.argv[1], 0)); print("open")
except OSError: print("closed")' "$3" "$4" "$5")
  if [ "$got" = "$2" ]; then passed=$((passed + 1)); else echo "FAIL $1: $got"; fi
}
for ((i = 0; i < 50; i++)); do (exec 3<>/dev/tcp/127.0.0.1/8002) 2>/dev/null && break; sleep 0.1; done

check "another machine, without the rules" open 10.9.0.50 10.9.0.199 11434 on_lan
nft -f "$2"
nft -f "$2" # a reload must work too
check "podman-server" open 10.9.0.200 10.9.0.199 11434 on_lan
check "another machine" closed 10.9.0.50 10.9.0.199 11434 on_lan
check "another machine over IPv6" closed fd09::50 fd09::199 11434 on_lan
check "another machine, another port" open 10.9.0.50 10.9.0.199 8002 on_lan
check "the desktop itself" open 127.0.0.1 127.0.0.1 11434
check "the desktop by its LAN address" open 10.9.0.199 10.9.0.199 11434

echo "$passed of $total passed"
[ "$passed" = "$total" ]
