import AppKit
import Foundation

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let size = NSSize(width: 1024, height: 1024)

guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size.width),
    pixelsHigh: Int(size.height),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else { fatalError("Unable to create icon bitmap") }

bitmap.size = size
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
NSColor.clear.setFill()
NSRect(origin: .zero, size: size).fill()

let iconRect = NSRect(x: 56, y: 56, width: 912, height: 912)
let iconPath = NSBezierPath(roundedRect: iconRect, xRadius: 220, yRadius: 220)
iconPath.addClip()

let gradient = NSGradient(colorsAndLocations:
    (NSColor(calibratedRed: 0.20, green: 0.55, blue: 1.0, alpha: 1), 0.0),
    (NSColor(calibratedRed: 0.42, green: 0.35, blue: 0.98, alpha: 1), 0.48),
    (NSColor(calibratedRed: 0.70, green: 0.24, blue: 0.95, alpha: 1), 1.0)
)
gradient?.draw(in: iconPath, angle: -45)

let glow = NSGradient(starting: NSColor.white.withAlphaComponent(0.22), ending: NSColor.white.withAlphaComponent(0))
glow?.draw(fromCenter: NSPoint(x: 260, y: 820), radius: 20, toCenter: NSPoint(x: 400, y: 650), radius: 560, options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])

// The mark is an open eye with a keyhole for a pupil: awake, but private.
let eye = NSBezierPath()
eye.move(to: NSPoint(x: 232, y: 512))
eye.curve(to: NSPoint(x: 792, y: 512), controlPoint1: NSPoint(x: 372, y: 744), controlPoint2: NSPoint(x: 652, y: 744))
eye.curve(to: NSPoint(x: 232, y: 512), controlPoint1: NSPoint(x: 652, y: 280), controlPoint2: NSPoint(x: 372, y: 280))
eye.close()
eye.lineWidth = 40
eye.lineJoinStyle = .round
NSColor.white.set()
eye.fill()
eye.stroke()

let keyhole = NSBezierPath()
keyhole.move(to: NSPoint(x: 490, y: 560))
keyhole.line(to: NSPoint(x: 534, y: 560))
keyhole.line(to: NSPoint(x: 562, y: 412))
keyhole.line(to: NSPoint(x: 462, y: 412))
keyhole.close()
keyhole.lineWidth = 18
keyhole.lineJoinStyle = .round
NSColor(calibratedRed: 0.42, green: 0.30, blue: 0.95, alpha: 1).set()
keyhole.fill()
keyhole.stroke()
NSBezierPath(ovalIn: NSRect(x: 446, y: 500, width: 132, height: 132)).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Unable to encode icon PNG")
}
try png.write(to: outputURL)
