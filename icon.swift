import AppKit
let img = NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { _ in
    func box(_ r: NSRect, _ c: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: c, yRadius: c) }
    NSGradient(colors: [.systemIndigo, .systemBlue, .systemTeal])!.draw(in: box(NSRect(x: 100, y: 100, width: 824, height: 824), 185), angle: -60)
    NSColor.white.setFill(); box(NSRect(x: 342, y: 232, width: 340, height: 560), 70).fill()
    NSColor.black.setFill(); NSBezierPath(ovalIn: NSRect(x: 494, y: 730, width: 36, height: 36)).fill()
    return true
}
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/icon.png"))
