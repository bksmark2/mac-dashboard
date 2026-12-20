#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"
temp=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf -- "$temp"' EXIT
cat > "$temp/main.swift" <<'SWIFT'
import SwiftUI
precondition(CoreGridPlan(count:10,width:700).rowSizes == [5,5])
precondition(CoreGridPlan(count:32,width:820).rowSizes == [8,8,8,8])
precondition(CoreGridPlan(count:32,width:475).rowSizes.count > 4)
for width:CGFloat in [90,350,480,640,820,1600] {
    for count in 1...128 {
        let plan=CoreGridPlan(count:count,width:width)
        precondition(plan.rowSizes.reduce(0,+)==count)
        precondition(plan.rowSizes.first! - plan.rowSizes.last! <= 1)
        precondition(CGFloat(plan.columns)*plan.side + CGFloat(plan.columns-1)*CoreGridPlan.spacing <= width+0.001)
        precondition(plan.side > 0)
    }
}
print("PASS: balanced CPU grids for 1–128 cores, including 10 and 32")
SWIFT
/usr/bin/swiftc CoreGrid.swift "$temp/main.swift" -o "$temp/test"
"$temp/test"
