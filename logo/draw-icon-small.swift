import AppKit
// Simplified artwork for 16 and 32 px: one window, three big dots, thick bars.
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
func render(_ px: Int, _ path: String) {
    let S = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let u = S / 32
    // the tile fills more of a small icon than the 824/1024 of the big one
    let tile = NSRect(x: 1 * u, y: 1 * u, width: 30 * u, height: 30 * u)
    NSGradient(starting: rgb(0x14161B), ending: rgb(0x2A2E38))!.draw(in: NSBezierPath(roundedRect: tile, xRadius: 7 * u, yRadius: 7 * u), angle: 90)
    // one light window (y up: top of window at 26)
    let win = NSRect(x: 5 * u, y: 5 * u, width: 22 * u, height: 21 * u)
    rgb(0xF5F4EF).setFill(); NSBezierPath(roundedRect: win, xRadius: 3 * u, yRadius: 3 * u).fill()
    // title bar band
    NSGraphicsContext.current?.saveGraphicsState()
    NSBezierPath(roundedRect: win, xRadius: 3 * u, yRadius: 3 * u).addClip()
    rgb(0xCFCCC2).setFill(); NSBezierPath(rect: NSRect(x: win.minX, y: win.maxY - 4.5 * u, width: win.width, height: 4.5 * u)).fill()
    NSGraphicsContext.current?.restoreGraphicsState()
    // three big status dots with thick bars
    let colors: [UInt32] = [0x3B82F6, 0xF59E0B, 0x22C55E]
    let widths: [CGFloat] = [10, 8, 9]
    for (i, cy) in [17.5, 12.5, 7.5].enumerated() {
        let y = CGFloat(cy) * u
        rgb(colors[i]).setFill()
        NSBezierPath(ovalIn: NSRect(x: 7.5 * u, y: y - 2 * u, width: 4 * u, height: 4 * u)).fill()
        rgb(i == 1 ? 0x2B2D33 : 0x8E8B82).setFill()
        NSBezierPath(roundedRect: NSRect(x: 13.5 * u, y: y - 1.1 * u, width: widths[i] * u, height: 2.2 * u), xRadius: 1.1 * u, yRadius: 1.1 * u).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
for px in [16, 32, 64] { render(px, CommandLine.arguments[1] + "/small-\(px).png") }
