import AppKit

let output = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed:CGFloat(rgb >> 16)/255, green:CGFloat(rgb >> 8 & 255)/255, blue:CGFloat(rgb & 255)/255, alpha:1)
}
func draw(_ path: NSBezierPath,_ top: Int,_ bottom: Int) {
    NSGradient(starting:color(bottom),ending:color(top))!.draw(in:path,angle:90)
}
func tile(_ x: Double,_ y: Double,_ w: Double,_ h: Double,_ radius: Double) -> NSBezierPath {
    NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:radius,yRadius:radius)
}
func circle(_ d: Double) -> NSBezierPath {
    NSBezierPath(ovalIn:NSRect(x:530-d/2,y:474-d/2,width:d,height:d))
}
for side in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels = side*scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,bitsPerSample:8,
            samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bitmap)
        let factor = CGFloat(pixels)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x:factor,y:factor)
        draw(tile(94,94,836,836,190),0x263e68,0x091a34)
        draw(tile(164,274,352,480,55),0x95edff,0x438bee)
        draw(tile(164,274,696,414,54),0x91eaff,0x358bff)
        draw(tile(197,320,630,304,35),0xffffff,0xd8e8ff)
        draw(tile(164,259,696,323,52),0x4cbfff,0x1762d9)
        let handle = NSBezierPath()
        handle.move(to:NSPoint(x:642,y:360))
        handle.line(to:NSPoint(x:784,y:218))
        handle.lineCapStyle = .round
        handle.lineWidth = 76
        color(0xf1faff).setStroke()
        handle.stroke()
        draw(circle(408),0xffffff,0xc0daff)
        draw(circle(342),0x081a3d,0x1c5399)
        draw(circle(274),0x1858a2,0x19c9e3)
        NSColor.white.withAlphaComponent(0.8).setFill()
        NSBezierPath(ovalIn:NSRect(x:452,y:497,width:70,height:70)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(side)x\(side)" + (scale == 1 ? "" : "@2x") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent(name))
    }
}
