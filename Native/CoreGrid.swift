import SwiftUI

struct CoreGridPlan {
    let columns: Int
    let rowSizes: [Int]
    let side: CGFloat
    static let spacing: CGFloat = 8

    init(count: Int, width: CGFloat) {
        let w = width.isFinite ? max(1,width) : 640
        guard count > 0 else {
            columns = 0; rowSizes = []; side = 0
            return
        }
        let gap = Self.spacing
        let capacity = min(count, max(1,Int(min(12,(w+gap)/(92+gap)))))
        let idealAspect = 1.65
        func score(_ c: Int) -> Double {
            let rows = (count+c-1)/c
            let aspect = Double(c)/Double(rows)
            let blanks = Double(c*rows-count)/Double(c*rows)
            return abs(log(aspect/idealAspect)) + 1.8*blanks
        }
        let c = (1...capacity).min { score($0)<score($1) } ?? 1
        let rows = (count+c-1)/c
        columns = c
        rowSizes = (0..<rows).map { count/rows + ($0<count%rows ? 1 : 0) }
        side = min(210,(w-CGFloat(c-1)*gap)/CGFloat(c))
    }
}

struct BalancedCoreGrid: Layout {
    func sizeThatFits(proposal: ProposedViewSize,subviews: Subviews,cache: inout ()) -> CGSize {
        let width=proposal.width ?? 640
        let plan=CoreGridPlan(count:subviews.count,width:width)
        let rows=plan.rowSizes.count
        return CGSize(width:width,height:CGFloat(rows)*plan.side+CGFloat(max(0,rows-1))*CoreGridPlan.spacing)
    }

    func placeSubviews(in bounds:CGRect,proposal:ProposedViewSize,subviews:Subviews,cache:inout ()) {
        let plan=CoreGridPlan(count:subviews.count,width:bounds.width)
        let gap=CoreGridPlan.spacing
        let cell=ProposedViewSize(width:plan.side,height:plan.side)
        var index=subviews.startIndex
        for (row,size) in plan.rowSizes.enumerated() {
            let span=CGFloat(size)*plan.side+CGFloat(size-1)*gap
            let left=bounds.midX-span/2
            let y=bounds.minY+CGFloat(row)*(plan.side+gap)
            for column in 0..<size {
                subviews[index].place(at:CGPoint(x:left+CGFloat(column)*(plan.side+gap),y:y),anchor:.topLeading,proposal:cell)
                index=subviews.index(after:index)
            }
        }
    }
}
