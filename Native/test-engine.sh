#!/bin/zsh
set -euo pipefail
engine="${1:-$HOME/.cache/macbook-dashboard/debug/macbook-dashboard}"
tmp=$(mktemp -d)
pid=""
trap '[[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true; /bin/rm -rf -- "$tmp"' EXIT
export HOME="$tmp/testuser"
base="$tmp/volume/Users/testuser/Documents"
mkdir -p "$HOME/.Trash" "$base/Test item/subfolder" "$base/Keep item"
echo test > "$base/Test item/subfolder/example.txt"
ln -s "$base/Keep item" "$base/Test item/link-only"
port=$((55500 + RANDOM % 8000))
token=$(/usr/bin/uuidgen)
MACDASH_NATIVE_TOKEN="$token" "$engine" --port "$port" --volume "$tmp/volume" >"$tmp/server.log" 2>&1 &
pid=$!
url="http://127.0.0.1:$port"
for i in {1..15}; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$url/api/metrics" || true)
  [[ "$code" == 403 ]] && break
  sleep .2
done
[[ "$code" == 403 ]]
header="X-MacDash-Token: $token"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -H "$header" "$url/")" == 404 ]]
curl -fsS -H "$header" "$url/api/metrics" | /usr/bin/python3 -c 'import json,sys; assert "memory_total" in json.load(sys.stdin)'
for i in {1..20}; do
  curl -fsS -H "$header" "$url/api/storage?path=Users/testuser/Documents&preview=1" > "$tmp/storage.json"
  identity=$(/usr/bin/python3 -c 'import sys,json; print(next((e.get("trash_id") or "" for e in json.load(sys.stdin).get("entries", []) if e["name"]=="Test item"), ""))' < "$tmp/storage.json")
  [[ -n "$identity" ]] && break
  sleep .15
done
[[ -n "$identity" ]]
post() {
  curl -sS -o "$tmp/reply" -w '%{http_code}' -H "$header" -H "Origin: $1" -H 'Content-Type: application/json' --data "{\"path\":\"Users/testuser/Documents/Test item\",\"trash_id\":\"$2\"}" "$url/api/delete"
}
[[ "$(post 'http://example.invalid' "$identity")" == 403 ]]
[[ "$(post "$url" '0:0')" == 403 ]]
[[ -d "$base/Test item" ]]
[[ "$(post "$url" "$identity")" == 200 ]] || { cat "$tmp/reply"; exit 1; }
[[ ! -e "$base/Test item" && -d "$base/Keep item" && ! -e "$HOME/.Trash/Test item" ]]
print 'PASS: token, origin, item identity, metrics, drill-down, permanent delete, Trash left empty, symlink target preserved'
