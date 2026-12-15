// Draws Sill's 1024px app icon: a window resting on a sill, on the blue tile Sift and Tuck use.
// (Not compiled into the app: build.sh builds it on its own.)
import AppKit
let s: CGFloat = 1024, inset: CGFloat = 100
let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { _ in
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(starting: NSColor(red: 0.40, green: 0.75, blue: 1.0, alpha: 1), ending: NSColor(red: 0.10, green: 0.45, blue: 0.95, alpha: 1))!.draw(in: path, angle: -90)
    NSColor.white.setFill()
    // the sill: a wide bar near the bottom, slightly wider than the window
    NSBezierPath(roundedRect: NSRect(x: 230, y: 250, width: 564, height: 70), xRadius: 22, yRadius: 22).fill()
    // the window: frame with four panes
    let frame = NSRect(x: 290, y: 340, width: 444, height: 430)
    let w = NSBezierPath(roundedRect: frame, xRadius: 40, yRadius: 40)
    let bar: CGFloat = 34, gap: CGFloat = 26
    let paneW = (frame.width - 2 * bar - gap) / 2, paneH = (frame.height - 2 * bar - gap) / 2
    for (cx, cy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
        let r = NSRect(x: frame.minX + bar + CGFloat(cx) * (paneW + gap), y: frame.minY + bar + CGFloat(cy) * (paneH + gap), width: paneW, height: paneH)
        w.append(NSBezierPath(roundedRect: r, xRadius: 14, yRadius: 14).reversed)
    }
    w.fill()
    return true
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
