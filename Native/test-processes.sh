#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
victim=""
trap '[[ -z "$victim" ]] || kill "$victim" 2>/dev/null || true; rm -rf "$dir"' EXIT
{ print 'import Foundation; import Darwin'; awk '/^struct ProcessReading/{on=1} /^private struct ProcessResourcesView/{exit} on' Processes.swift; } > "$dir/main.swift"
cat >> "$dir/main.swift" <<'SWIFT'
let example = ProcessReading.parse("""
42 1 5 localuser 120.5 1024 R+ 1:02.30 /Applications/My App.app/Contents/MacOS/My App
43 1 5 localuser nan 1 T 0:00.01 invalid
0 0 0 root 4.5 4096 R 1-02:01:00.00 kernel_task
""")
precondition(example.count == 2 && example[0].name == "My App" && example[0].group == 5)
precondition(example[0].cpu == 120.5 && example[0].memory == 1_048_576)
precondition(abs(example[0].cpuSeconds-62.3) < 0.0001 && example[1].cpuSeconds == 93660)
let pid=Int32(CommandLine.arguments[1])!
let live=try ProcessReading.sample()
precondition(live.contains { $0.pid == 1 && $0.owner == "root" })
precondition(live.contains { $0.pid == pid && $0.threads == 1 })
precondition(EndableProcess.identify(1) == nil && EndableProcess.identify(getpid()) == nil)
let resources=try ProcessResources.load(pid:pid)
precondition(!resources.entries.isEmpty)
let parsed=ProcessResources.parse("p42\nf10\ntIPv4\nPTCP\nn127.0.0.1:8080\n")
precondition(parsed.entries.first?.kind == "TCP")
precondition(parsed.entries.first?.address == "127.0.0.1:8080")
let target=EndableProcess.identify(pid)!
let force = CommandLine.arguments.dropFirst(2).first == "force"
precondition(target.stillMatches && target.send(force:force))
print("Process parsing, live metrics, eligibility, and disposable-process termination passed.")
SWIFT
xcrun swiftc "$dir/main.swift" -o "$dir/test"
sleep 25 & victim=$!
"$dir/test" "$victim"
code=0
wait "$victim" || code=$?
victim=""
[[ "$code" == "143" ]]

sleep 25 & victim=$!
"$dir/test" "$victim" force
code=0
wait "$victim" || code=$?
victim=""
[[ "$code" == "137" ]]
