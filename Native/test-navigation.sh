#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"
temp=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf -- "$temp"' EXIT
cat > "$temp/main.swift" <<'SWIFT'
import Foundation
import SwiftUI
var h = FolderHistory()
h.visit("Users")
h.visit("Users/Shared")
h.visit("Users/Shared")
precondition(h.move(.back) == "Users")
precondition(h.move(.back) == "")
precondition(h.move(.back) == nil)
precondition(h.move(.forward) == "Users")
h.visit("Applications")
precondition(h.move(.forward) == nil)
var swipe = FolderSwipe()
swipe.begin()
swipe.accumulate(x:80,y:8)
precondition(swipe.finish() == .back)
precondition(swipe.finish() == nil)
swipe.begin()
swipe.accumulate(x:-90,y:8)
precondition(swipe.finish() == .forward)
swipe.begin()
swipe.accumulate(x:65,y:65)
precondition(swipe.finish() == nil)
swipe.begin()
swipe.accumulate(x:30,y:0)
precondition(swipe.finish() == nil)
swipe.begin()
swipe.accumulate(x:100,y:0)
swipe.cancel()
precondition(swipe.finish() == nil)
precondition(RingHit.angle(dx:0,dy:0,radius:100) == nil)
precondition(RingHit.angle(dx:101,dy:0,radius:100) == nil)
precondition(RingHit.angle(dx:80,dy:0,radius:100) == 0)
precondition(RingHit.angle(dx:0,dy:-80,radius:100) == -90)
precondition(RingHit.angle(dx:0,dy:80,radius:100) == 90)
precondition(RingHit.angle(dx:-80,dy:0,radius:100) == 180)
let chart = CGRect(x: 0, y: 0, width: 300, height: 300)
let left = ArcSlice(start: 90, end: 270).path(in: chart)
let right = ArcSlice(start: -90, end: 90).path(in: chart)
precondition(right.contains(CGPoint(x:272,y:150)))
precondition(left.contains(CGPoint(x:28,y:150)))
precondition(!right.contains(CGPoint(x:28,y:150)))
precondition(!left.contains(CGPoint(x:272,y:150)))
for p in [CGPoint(x:150,y:28),CGPoint(x:150,y:150),CGPoint(x:150,y:272)] {
    precondition(!left.contains(p) && !right.contains(p))
}
for degrees in [-1.6,1.6] {
    let r = degrees * Double.pi / 180
    let p = CGPoint(x:150+122*sin(r), y:150+122*cos(r))
    precondition(!left.contains(p) && !right.contains(p))
}
let slim = ArcSlice(start:-6,end:6).path(in:chart)
for x in [254.0,298.0] {
    precondition(slim.contains(CGPoint(x:x,y:150)))
    precondition(right.contains(CGPoint(x:x,y:150)))
}
let tiny = ArcSlice(start: -2,end: 2).path(in: chart)
precondition(tiny.contains(CGPoint(x:272,y:150)))
let single = ArcSlice(start: -90,end: 270).path(in: chart)
precondition(single.contains(CGPoint(x:150,y:272)))
precondition(!single.contains(CGPoint(x:150,y:150)))
for chartWidth in [420.0, 620.0, 720.0] {
    let box = CGSize(width:chartWidth,height:420)
    let angles = Array(0..<9).map { -72.0 + Double($0)*0.3 }
    let labels = RingCallouts.arrange(angles:angles,box:box,radius:100,labelWidth:90)
    precondition(Set(labels.map(\.id)).count == angles.count)
    for side in [true,false] {
        let rows = labels.filter { $0.isRight == side }
        for (i,row) in rows.enumerated() {
            precondition(row.center.y >= 21.99 && row.center.y <= 398.01)
            precondition(abs(hypot(row.tip.x-box.width/2,row.tip.y-box.height/2)-105) < 0.01)
            if i>0 { precondition(row.center.y-rows[i-1].center.y >= 41) }
        }
    }
}
for weights in [[9000,700,400,200,30,10,5,4,1],[9,9,9,9],[900,1],[900]] as [[Int64]] {
    let widths = RingComposition.widths(weights)
    precondition(widths.count == weights.count && abs(widths.reduce(0,+)-360) < 0.001)
    let total=Double(weights.reduce(0,+))
    precondition(zip(widths,weights).allSatisfy { abs($0.0/360 - Double($0.1)/total) < 0.000001 })
    var start=RingComposition.start(widths)
    let angles=widths.map { span -> Double in
        defer { start+=span }
        return start+span/2
    }
    let sides=RingCallouts.arrange(angles:angles,box:CGSize(width:720,height:462),radius:200,labelWidth:120)
    precondition(abs(sides.filter(\.isRight).count * 2 - weights.count) <= 1)
}
precondition(DockLift.amount(index:1,hovered:nil) == 0)
precondition(DockLift.amount(index:1,hovered:1) == 1)
precondition(DockLift.amount(index:0,hovered:1) == DockLift.amount(index:2,hovered:1))
precondition(DockLift.amount(index:3,hovered:0) == 0)
print("PASS: folder history, swipe filtering, curved segment placement, and gap hit tests")
SWIFT
/usr/bin/swiftc FolderNavigation.swift StorageBubbles.swift "$temp/main.swift" -o "$temp/test"
"$temp/test"
