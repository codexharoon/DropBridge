// Draws the app icon: the bridge between the Mac (blue) and the phone (green).
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    let tile = CGPath(roundedRect: .init(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
    let space = CGColorSpaceCreateDeviceRGB()
    func color(_ r: Double, _ g: Double, _ b: Double) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: 1) }
    c.saveGState(); c.addPath(tile); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [color(1, 1, 1), color(0.90, 0.93, 0.96)] as CFArray, locations: nil)!,
                         start: .init(x: 0, y: 924), end: .init(x: 0, y: 100), options: [])
    c.restoreGState()
    let blue = color(0.04, 0.48, 1), green = color(0.16, 0.72, 0.38)
    let arc = CGMutablePath()
    arc.move(to: .init(x: 290, y: 420)); arc.addQuadCurve(to: .init(x: 734, y: 420), control: .init(x: 512, y: 860))
    c.saveGState()
    c.addPath(arc.copy(strokingWithWidth: 74, lineCap: .round, lineJoin: .round, miterLimit: 1)); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [blue, green] as CFArray, locations: nil)!,
                         start: .init(x: 290, y: 0), end: .init(x: 734, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
    for (x, fill) in [(290.0, blue), (734.0, green)] {
        c.setFillColor(fill); c.fillEllipse(in: .init(x: x - 88, y: 332, width: 176, height: 176))
        c.setFillColor(color(1, 1, 1)); c.fillEllipse(in: .init(x: x - 34, y: 386, width: 68, height: 68))
    }
    return rep.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
