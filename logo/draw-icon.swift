import AppKit
let S: CGFloat = 1024
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
let img = NSImage(size: NSSize(width: S, height: S), flipped: true) { _ in
    // macOS icon tile: 824 px rounded square centered, dark gradient
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 28; shadow.shadowOffset = NSSize(width: 0, height: -10); shadow.set()
    NSGradient(starting: rgb(0x2A2E38), ending: rgb(0x14161B))!.draw(in: tilePath, angle: 90)
    NSGraphicsContext.current?.restoreGraphicsState()
    // a window underneath: this one floats on top of it
    let back = NSRect(x: 170, y: 196, width: 520, height: 420)
    rgb(0x444955).setFill(); NSBezierPath(roundedRect: back, xRadius: 48, yRadius: 48).fill()
    rgb(0x575D6A).setFill()
    let backBar = NSBezierPath(roundedRect: NSRect(x: back.minX, y: back.minY, width: back.width, height: 70), xRadius: 48, yRadius: 48)
    backBar.append(NSBezierPath(rect: NSRect(x: back.minX, y: back.minY + 36, width: back.width, height: 34))); backBar.fill()
    // floating window
    let win = NSRect(x: 262, y: 284, width: 564, height: 524)
    NSGraphicsContext.current?.saveGraphicsState()
    let s2 = NSShadow(); s2.shadowColor = NSColor.black.withAlphaComponent(0.45)
    s2.shadowBlurRadius = 40; s2.shadowOffset = NSSize(width: 0, height: -18); s2.set()
    rgb(0xF5F4EF).setFill(); NSBezierPath(roundedRect: win, xRadius: 56, yRadius: 56).fill()
    NSGraphicsContext.current?.restoreGraphicsState()
    // title bar
    let bar = NSBezierPath(roundedRect: NSRect(x: win.minX, y: win.minY, width: win.width, height: 96), xRadius: 56, yRadius: 56)
    bar.append(NSBezierPath(rect: NSRect(x: win.minX, y: win.minY + 50, width: win.width, height: 46)))
    rgb(0xE4E2DA).setFill(); bar.fill()
    for (i, c) in [0xC9C6BC, 0xC9C6BC, 0xC9C6BC].enumerated() {
        rgb(UInt32(c)).setFill()
        NSBezierPath(ovalIn: NSRect(x: win.minX + 44 + CGFloat(i) * 46, y: win.minY + 34, width: 28, height: 28)).fill()
    }
    // the track: vertical line through three status nodes, each with a task bar
    let x: CGFloat = win.minX + 108
    let ys: [CGFloat] = [win.minY + 190, win.minY + 318, win.minY + 446]
    let track = NSBezierPath(); track.move(to: NSPoint(x: x, y: ys[0])); track.line(to: NSPoint(x: x, y: ys[2]))
    track.lineWidth = 14; track.lineCapStyle = .round; rgb(0xCFCCC2).setStroke(); track.stroke()
    let colors: [UInt32] = [0x3B82F6, 0xF59E0B, 0x22C55E]
    let widths: [CGFloat] = [330, 260, 300]
    for (i, y) in ys.enumerated() {
        rgb(0xF5F4EF).setFill(); NSBezierPath(ovalIn: NSRect(x: x - 44, y: y - 44, width: 88, height: 88)).fill()
        rgb(colors[i]).setFill(); NSBezierPath(ovalIn: NSRect(x: x - 34, y: y - 34, width: 68, height: 68)).fill()
        rgb(i == 1 ? 0x2B2D33 : 0x9C998F, i == 1 ? 1 : 0.55).setFill()
        NSBezierPath(roundedRect: NSRect(x: x + 78, y: y - 17, width: widths[i], height: 34), xRadius: 17, yRadius: 17).fill()
    }
    return true
}
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
