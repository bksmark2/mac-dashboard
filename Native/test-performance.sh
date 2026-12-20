#!/bin/zsh
set -euo pipefail
engine="${1:-$HOME/Applications/Mac Dashboard.app/Contents/MacOS/macbook-dashboard-engine}"
tmp=$(mktemp -d)
pid=""
trap '[[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true; /bin/rm -rf -- "$tmp"' EXIT
mkdir "$tmp/volume"
token=$(/usr/bin/uuidgen)
port=$((55500 + RANDOM % 8000))
MACDASH_NATIVE_TOKEN="$token" "$engine" --port "$port" --volume "$tmp/volume" >"$tmp/server.log" 2>&1 &
pid=$!
sample() { curl -fsS -H "X-MacDash-Token: $token" "http://127.0.0.1:$port/api/metrics"; }
for i in {1..20}; do
  if sample >"$tmp/first" 2>/dev/null; then break; fi
  sleep .15
done
sleep 1.15
sample >"$tmp/second"
/usr/bin/python3 - "$tmp/first" "$tmp/second" "$(/usr/sbin/sysctl -n hw.logicalcpu)" <<'PY'
import json,sys
first=json.load(open(sys.argv[1]))
new=json.load(open(sys.argv[2]))
assert new["sampled_at"]>first["sampled_at"]
assert new["core_count"]==len(new["cpu_cores"])==int(sys.argv[3])
assert all(0<=core<=100 for core in new["cpu_cores"])
kinds=new.get("core_types")
if new.get("chip")=="Apple M1 Pro" and new["core_count"]==10:
    assert kinds==["Efficiency"]*2+["Performance"]*8, kinds
assert 0<=new["runnable_count"]<=new["process_count"]<=new["thread_count"] and new["process_count"]>0
assert "nominal_cpu_hz" in new
print("Verified live thread count:",new["thread_count"])
assert all(k in new for k in ("cpu","memory_used","gpu","disk_read","disk_write","rx","tx"))
m=new["memory_details"]
assert m["wired"]>0 and m["free"]>=0 and m["page_size"]>0
d=new["disk_details"]
assert 0<=d["available"]<=d["capacity"] and d["used"]>=0
if d["bytes"] is not None:
    assert len(d["bytes"])==2 and all(x>=0 for x in d["bytes"])
n=new["network_details"]
if n is not None:
    assert n["mtu"]>0 and len(n["bytes"])==len(n["packets"])==len(n["errors"])==2
print("Verified memory, startup-volume capacity, and network interface details" if n is not None else "Verified memory and capacity; no default network interface")
gpu=new["gpu_details"]
if new.get("chip")=="Apple M1 Pro" and new["core_count"]==10:
    assert gpu["cores"] in (14,16),gpu
for name in ("renderer","tiler"):
    assert gpu[name] is None or 0<=gpu[name]<=100
print("GPU:",gpu["cores"],"cores; supported engine counters within 0–100%")
print("PASS: live samples from",new["core_count"],"cores and process counts; other performance fields present")
print("Core types:", kinds)
print("Available readings:",", ".join(k for k in ("cpu","memory_used","gpu","disk_read","disk_write","rx","tx") if new[k] is not None))
PY
