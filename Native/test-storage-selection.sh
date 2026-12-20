#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{ print 'import Foundation'; awk '/^struct Entry:/{go=1} /^struct Crumb:/{go=0} /^extension Entry/{go=1} /^struct StorageSelection/{go=1} /^private struct StorageBatch:/{go=0} go' Dashboard.swift; } > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
func entry(_ name:String,_ token:String?,_ bytes:Int64=1)->Entry {
    Entry(name:name,path:"fixture/"+name,kind:"folder",bytes:bytes,can_trash:token != nil,trash_id:token)
}
var selection=StorageSelection()
let a=entry("first","first instance")
let b=entry("second","second instance")
let protected=entry("protected",nil)
selection.set(a,selected:true); selection.set(b,selected:true); selection.set(protected,selected:true)
precondition(selection.matching([b,protected,a]).map(\.name) == ["second","first"])
precondition(selection.contains(entry("first","first instance",200)))
precondition(!selection.contains(entry("first","replacement")))
selection.reconcile([entry("first","replacement"),b])
precondition(selection.matching([a,b,protected]).map(\.name) == ["second"])
selection.set(b,selected:false)
precondition(selection.matching([b]).isEmpty)
selection.selectAll(in:[a,b,protected])
precondition(selection.matching([a,b,protected]).map(\.name) == ["first","second"])
selection.set(a,selected:false)
precondition(selection.matching([a,b,protected]).map(\.name) == ["second"])
print("PASS: select all, protected exclusions, deselection, refresh, and replacement identity")
SWIFT
xcrun swiftc "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
