#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}/.."
temp=$(mktemp -d)
pid=""
trap '[[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true; rm -rf -- "$temp"' EXIT
cat >"$temp/fixture.py" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import sys, time, urllib.parse
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        n = int(urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)["bytes"][0])
        self.send_response(200)
        self.send_header("Content-Length", str(n))
        self.end_headers()
        for at in range(0,n,262144):
            self.wfile.write(bytes(min(262144,n-at)))
            if n>1: time.sleep(.025)
        with open(sys.argv[2],"a") as log: print("get",n,file=log)
    def do_POST(self):
        initial = remaining = int(self.headers["Content-Length"])
        while remaining:
            chunk = self.rfile.read(min(remaining,262144))
            if not chunk: return
            remaining -= len(chunk)
            time.sleep(.025)
        with open(sys.argv[2],"a") as log: print("post",initial,file=log)
        self.send_response(200)
        self.send_header("Content-Length","0")
        self.end_headers()
server=ThreadingHTTPServer(("127.0.0.1",0),Handler)
open(sys.argv[1],"w").write(str(server.server_address[1]))
server.serve_forever()
PY
/usr/bin/python3 "$temp/fixture.py" "$temp/port" "$temp/traffic" >"$temp/server.log" 2>&1 & pid=$!
for i in {1..25}; do [[ -s "$temp/port" ]] && break; sleep .1; done
port=$(cat "$temp/port")
{
  echo 'import Foundation'
  sed -n '/^private struct SpeedTestResult/,$p' Native/SpeedTest.swift | sed "s#https://speed.cloudflare.com#http://127.0.0.1:$port#"
  cat <<'SWIFT'
@main struct Check {
    @MainActor static func main() async throws {
        let probe=PingQuality.parse("""
        64 bytes: icmp_seq=0 ttl=55 time=10.0 ms
        64 bytes: icmp_seq=1 ttl=55 time=14.0 ms
        64 bytes: icmp_seq=3 ttl=55 time=12.0 ms
        4 packets transmitted, 3 packets received, 25.0% packet loss
        """)
        precondition(probe?.ping==12 && probe?.jitter==4 && probe?.loss==25)
        let lost=PingQuality.parse("8 packets transmitted, 0 packets received, 100.0% packet loss")
        precondition(lost?.ping==nil && lost?.jitter==nil && lost?.loss==100)
        var down=0, up=0, stages:[String]=[]
        var downloadReady=false
        let result=try await ConnectionSpeedTest.measure(progress:{ stages.append($0) },
            responseReady:{ precondition($0>=0) },downloadReady:{ downloadReady=$0>0 },
            rate:{ value,upload in
                guard value>0 else {return}
                if upload {precondition(downloadReady); up+=1} else {down+=1}
            })
        precondition(stages.count==2 && down>=2 && up>=2 && result.down>0 && result.up>0)
    }
}
SWIFT
} >"$temp/Check.swift"
/usr/bin/swiftc -parse-as-library "$temp/Check.swift" -o "$temp/check"
"$temp/check"
/usr/bin/python3 - "$temp/traffic" <<'PY'
import sys
entries=[(op,int(n)) for op,n in (line.split() for line in open(sys.argv[1]))]
assert [n for op,n in entries if op=="get" and n>1]==[8_000_000]*8, entries
assert [n for op,n in entries if op=="post"]==[8_000_000]*4, entries
print("PASS: 64 MB downloaded, 32 MB uploaded, both gauges updated from real local transfers")
PY
