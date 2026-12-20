import SwiftUI

/// A glass bead bent around the ring. Arc lengths represent measured proportions.
struct ArcSlice: Shape, Equatable {
    let start: Double, end: Double

    var highlight: UnitPoint {
        let mid = (start+end) * .pi / 360
        return UnitPoint(x:0.47+cos(mid)*0.41,y:0.45+sin(mid)*0.41)
    }

    /// The same inner and outer radii for every amount, with rounded ends that
    /// adapt to the available angle instead of changing the ring's thickness.
    func path(in rect: CGRect) -> Path {
        let origin = CGPoint(x:rect.midX,y:rect.midY)
        let outer = min(rect.width,rect.height)/2
        let inner = outer*0.68
        let span = end-start
        guard outer>0,span>0 else { return Path() }
        // Open a seam between beads, capped for tiny spans so they still have a body.
        let gap = min(2.6,span*0.16)
        let a = start+gap, b = end-gap
        let cap = min((b-a)*0.43,13.0)
        func point(_ radius:Double,_ angle:Double) -> CGPoint {
            let rad=angle * .pi / 180
            return CGPoint(x:origin.x+cos(rad)*radius,y:origin.y+sin(rad)*radius)
        }
        var shape=Path()
        shape.move(to:point(outer,a+cap))
        shape.addArc(center:origin,radius:outer,startAngle:.degrees(a+cap),endAngle:.degrees(b-cap),clockwise:false)
        shape.addCurve(to:point(inner,b-cap),control1:point(outer,b+cap*0.30),
                       control2:point(inner,b+cap*0.30))
        shape.addArc(center:origin,radius:inner,startAngle:.degrees(b-cap),endAngle:.degrees(a+cap),clockwise:true)
        shape.addCurve(to:point(outer,a+cap),control1:point(inner,a-cap*0.30),
                       control2:point(outer,a-cap*0.30))
        shape.closeSubpath()
        return shape
    }
}

enum RingCallouts {
    struct Label: Identifiable {
        let id: Int
        let isRight: Bool
        let tip: CGPoint
        let elbow: CGPoint
        let end: CGPoint
        let center: CGPoint
    }

    static func arrange(angles: [Double], box: CGSize, radius: Double, labelWidth: Double) -> [Label] {
        let x = box.width / 2, y = box.height / 2
        let upper = 22.0, lower = max(upper, box.height - 22)
        let markers = angles.enumerated().map { index, degrees in
            let a = degrees * .pi / 180
            return (index: index, dx: cos(a), dy: sin(a))
        }
        return [false, true].flatMap { right -> [Label] in
            let group = markers.filter { ($0.dx >= 0) == right }.sorted {
                $0.dy == $1.dy ? $0.index < $1.index : $0.dy < $1.dy
            }
            guard !group.isEmpty else { return [] }
            let spacing = min(45, (lower-upper) / Double(max(1,group.count-1)))
            var positions = group.map { min(lower,max(upper,y + $0.dy*(radius+37))) }
            for i in positions.indices.dropFirst() { positions[i] = max(positions[i],positions[i-1]+spacing) }
            positions[positions.count-1] = min(lower,positions[positions.count-1])
            for i in positions.indices.dropLast().reversed() { positions[i] = min(positions[i],positions[i+1]-spacing) }
            return group.enumerated().map { rank, m in
                let rail = right ? box.width-labelWidth : labelWidth
                let sign = right ? 1.0 : -1.0
                let tip = CGPoint(x:x+m.dx*(radius+5),y:y+m.dy*(radius+5))
                let elbow = CGPoint(x:x+m.dx*(radius+16),y:y+m.dy*(radius+16))
                return Label(id:m.index,isRight:right,tip:tip,elbow:elbow,
                             end: CGPoint(x:rail-sign*7,y:positions[rank]),
                             center:CGPoint(x:rail+sign*labelWidth/2,y:positions[rank]))
            }
        }
    }
}

enum RingComposition {
    static func widths(_ values:[Int64]) -> [Double] {
        let total=values.reduce(0.0) { $0 + Double($1) }
        guard total>0,!values.isEmpty else { return [] }
        return values.map { Double($0)/total*360 }
    }

    /// Keep adjacent bubbles adjacent while spreading label endpoints around the chart.
    static func start(_ widths:[Double]) -> Double {
        guard widths.count > 1 else { return -90 }
        var cursor=0.0
        let mids=widths.map { width -> Double in
            defer { cursor += width }
            return cursor+width/2
        }
        let ideal=Double(widths.count)/2
        var best = (score:Double.infinity, angle:-90.0)
        let stops = ([0.0,360.0]+mids.flatMap { mid in
            [90.0,270.0].map { ($0-mid+360).truncatingRemainder(dividingBy:360) }
        }).sorted()
        let candidates = stride(from:0.0,to:360.0,by:2.0).map { $0 }
            + zip(stops,stops.dropFirst()).map { ($0.0+$0.1)/2 }
        for degrees in candidates {
            let angles=mids.map { ($0+degrees) * .pi / 180 }
            let right=angles.filter { cos($0)>=0 }.map { sin($0) }.sorted()
            let left=angles.filter { cos($0)<0 }.map { sin($0) }.sorted()
            func crowding(_ y:[Double])->Double {
                zip(y,y.dropFirst()).reduce(0.0) { $0 + pow(max(0,0.22-($1.1-$1.0)),2) }
            }
            let balance=abs(Double(right.count)-ideal)
            let vertical=abs(angles.reduce(0.0) { $0+sin($1) }/Double(angles.count))
            let score=balance*20+(crowding(right)+crowding(left))*8+vertical*1.1
            if score < best.score { best=(score,Double(degrees)) }
        }
        return best.angle
    }
}
