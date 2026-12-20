import Foundation

struct StorageBubblePlacement {
    let x:Double, y:Double, radius:Double
}
enum StorageBubbleLayout {
    static func pack(_ weights:[Int64], width:Double, height:Double) -> [StorageBubblePlacement] {
        guard width > 0, height > 0, let maximum=weights.max(), maximum>0 else { return [] }
        var result:[StorageBubblePlacement]=[]
        for weight in weights {
            let r=max(14,86*sqrt(Double(max(0,weight))/Double(maximum)))
            var picked:StorageBubblePlacement?
            if result.isEmpty { picked=StorageBubblePlacement(x:0,y:0,radius:r) }
            else {
                for step in 1...160 {
                    let distance=Double(step)*3.0
                    for spoke in 0..<72 {
                        let angle=(Double(spoke)*5 + Double(step)*7 - 30) * .pi / 180
                        let x=cos(angle)*distance
                        let y=sin(angle)*distance*0.78
                        if result.allSatisfy({ hypot(x-$0.x,y-$0.y) >= r+$0.radius+7 }) {
                            picked=StorageBubblePlacement(x:x,y:y,radius:r)
                            break
                        }
                    }
                    if picked != nil { break }
                }
            }
            result.append(picked ?? StorageBubblePlacement(x:(result.map{$0.x+$0.radius}.max() ?? 0)+r+7,y:0,radius:r))
        }
        let left=result.map{$0.x-$0.radius}.min()!, right=result.map{$0.x+$0.radius}.max()!
        let top=result.map{$0.y-$0.radius}.min()!, bottom=result.map{$0.y+$0.radius}.max()!
        let factor=min(1.34,width/(right-left),height/(bottom-top))
        return result.map { .init(x:width/2+($0.x-(left+right)/2)*factor,
                                  y:height/2+($0.y-(top+bottom)/2)*factor,radius:$0.radius*factor) }
    }
}
