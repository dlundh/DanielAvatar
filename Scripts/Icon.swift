import AppKit

// A head-and-shoulders silhouette inside a rounded square, with sound waves: "your avatar, speaking".
let size = 1024.0
let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    let inset = 100.0
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let shape = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 30
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.set()
    NSGradient(colors: [NSColor(calibratedRed: 0.07, green: 0.36, blue: 0.47, alpha: 1),
                        NSColor(calibratedRed: 0.05, green: 0.12, blue: 0.24, alpha: 1)])!.draw(in: shape, angle: -90)
    NSGraphicsContext.current?.restoreGraphicsState()

    shape.addClip()
    let skin = NSColor(calibratedRed: 0.93, green: 0.95, blue: 0.97, alpha: 1)
    skin.setFill()
    NSBezierPath(ovalIn: NSRect(x: 310, y: 470, width: 270, height: 310)).fill()          // head
    NSBezierPath(roundedRect: NSRect(x: 200, y: 60, width: 490, height: 380), xRadius: 200, yRadius: 200).fill() // shoulders

    let teal = NSColor(calibratedRed: 0.36, green: 0.92, blue: 0.86, alpha: 1)
    teal.setStroke()
    for (i, r) in [70.0, 130.0, 190.0].enumerated() {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 600, y: 620), radius: r, startAngle: -38, endAngle: 38)
        arc.lineWidth = 34 - Double(i) * 6
        arc.lineCapStyle = .round
        teal.withAlphaComponent(1 - Double(i) * 0.25).setStroke()
        arc.stroke()
    }
    return true
}
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
