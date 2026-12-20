#!/bin/zsh
set -euo pipefail
engine="${1:-$HOME/Applications/Mac Dashboard.app/Contents/MacOS/macbook-dashboard-engine}"
tmp=$(mktemp -d)
pid=""
trap '[[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true; /bin/rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/volume/Alpha" "$tmp/volume/Beta" "$tmp/volume/CloudStorage"
echo fixture > "$tmp/volume/Beta/keep"
token=$(/usr/bin/uuidgen)
port=$((55500 + RANDOM % 8000))
MACDASH_NATIVE_TOKEN="$token" "$engine" --port "$port" --volume "$tmp/volume" >"$tmp/server.log" 2>&1 &
pid=$!
request() { curl -fsS -H "X-MacDash-Token: $token" "http://127.0.0.1:$port/api/storage" >"$tmp/storage.json" 2>/dev/null; }
alpha() { /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); assert not any(e["name"]=="CloudStorage" for e in d.get("entries",[])); print(next((e["bytes"] for e in d.get("entries",[]) if e["name"]=="Alpha"),"pending"))' <"$tmp/storage.json"; }
for i in {1..30}; do
  if request; then initial=$(alpha); [[ "$initial" == pending ]] || break; fi
  sleep .2
done
[[ "$initial" != pending ]]
grep -q 'Storage file watcher: true' "$tmp/server.log"
dd if=/dev/urandom of="$tmp/volume/Alpha/created.bin" bs=65536 count=2 2>/dev/null
for i in {1..25}; do
  if request; then now=$(alpha); [[ "$now" != pending && "$now" -gt "$initial" ]] && break; fi
  sleep 1
done
[[ "$now" != pending && "$now" -gt "$initial" ]]
print 'PASS: watched file creation updates ancestor storage without a refresh request'
