import AppKit
import CoreGraphics

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed:r,green:g,blue:b,alpha:a)
}
func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace:cs,colors:colors as CFArray,locations:nil)!
}
func bubble(_ start: CGFloat,_ end: CGFloat, _ width:CGFloat) -> CGPath {
    let a=(start+13) * .pi / 180, b=(end-13) * .pi / 180
    let p=CGMutablePath()
    p.addArc(center:CGPoint(x:512,y:515),radius:260,startAngle:a,endAngle:b,clockwise:false)
    return p.copy(strokingWithWidth:width,lineCap:.round,lineJoin:.round,miterLimit:10)
}
func render(_ side:Int) -> Data {
    let c=CGContext(data:nil,width:side,height:side,bitsPerComponent:8,bytesPerRow:0,
                    space:cs,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale=CGFloat(side)/1024
    c.scaleBy(x:scale,y:scale)
    let tile=CGPath(roundedRect:CGRect(x:101,y:103,width:822,height:822),
                    cornerWidth:188,cornerHeight:188,transform:nil)
    c.saveGState(); c.addPath(tile); c.clip()
    c.drawLinearGradient(gradient([rgba(1,1,1,0.98),rgba(0.94,0.95,0.98,0.94)]),
                         start:CGPoint(x:312,y:900),end:CGPoint(x:670,y:103),
                         options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    c.restoreGState()
    c.addPath(tile); c.setStrokeColor(rgba(1,1,1,0.80)); c.setLineWidth(4); c.strokePath()
    let sectors: [(CGFloat,CGFloat,CGColor,CGColor)] = [
        (-30,38,rgba(0.60,0.89,0.27),rgba(0.15,0.67,0.37)),
        (38,91,rgba(1,0.84,0.26),rgba(1,0.59,0.18)),
        (91,153,rgba(1,0.48,0.44),rgba(0.94,0.22,0.38)),
        (153,261,rgba(0.80,0.55,0.96),rgba(0.42,0.25,0.78)),
        (261,330,rgba(0.31,0.78,1),rgba(0.12,0.43,0.84))
    ]
    c.saveGState(); c.addPath(tile); c.clip()
    for (a,b,light,dark) in sectors {
        let path=bubble(a,b,98)
        let m=(a+b) * .pi / 360
        let outer=CGPoint(x:512+cos(m)*314,y:515+sin(m)*314)
        let inner=CGPoint(x:512+cos(m)*196,y:515+sin(m)*196)
        c.saveGState()
        c.setShadow(offset:CGSize(width:0,height:-8),blur:13,color:dark.copy(alpha:0.23))
        c.setFillColor(dark.copy(alpha:0.55)!); c.addPath(path); c.fillPath(); c.restoreGState()
        c.saveGState(); c.addPath(path); c.clip()
        c.drawLinearGradient(gradient([light,dark]),start:outer,end:inner,
                             options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        c.drawRadialGradient(gradient([rgba(1,1,1,0.44),rgba(1,1,1,0)]),
                             startCenter:outer,startRadius:0,
                             endCenter:outer,endRadius:114,options:[])
        c.setStrokeColor(rgba(1,1,1,0.44)); c.setLineWidth(7); c.addPath(path); c.strokePath()
        c.restoreGState()
    }
    c.restoreGState()
    return NSBitmapImageRep(cgImage:c.makeImage()!).representation(using:.png,properties:[:])!
}
let destination=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    try render(size).write(to:destination.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size*2).write(to:destination.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
