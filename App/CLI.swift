import AppKit
import CompanionKit
import Foundation

/// Command-line helpers: `--list` and `--probe` diagnose the network, `--render-icon` is used by the build.
enum CLI {
    @MainActor
    static func run(_ arguments: [String]) -> Bool {
        switch arguments.first {
        case "--list", "--probe":
            diagnose(probe: arguments[0] == "--probe")
            return true
        case "--render-icon" where arguments.count == 2:
            renderIcon(to: URL(fileURLWithPath: arguments[1]))
            return true
        default: return false
        }
    }

    /// Probing shows nothing on the TV and doesn't pair.
    @MainActor
    private static func diagnose(probe: Bool) {
        var devices: [TVDevice] = []
        let browser = TVBrowser(onChange: { devices = $0 }, onProblem: { if let problem = $0 { print("Browsing: \(problem.message)") } })
        browser.start()
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        if devices.isEmpty { print("No Apple TVs found.") }
        guard probe else { return devices.forEach { print("\($0.name)\t\($0.model ?? "?")\t\($0.id)") } }
        var remaining = devices.count
        for device in devices {
            Task { @MainActor in
                let session = CompanionSession(endpoint: device.endpoint)
                do {
                    try await session.open()
                    print("\(device.name): OK, identifies as \(try await session.probe())")
                } catch { print("\(device.name): \(error.localizedDescription)") }
                session.close()
                remaining -= 1
            }
        }
        while remaining > 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    @MainActor
    private static func renderIcon(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = size * scale
                guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 0, bitsPerPixel: 0) else { continue }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                drawIcon(CGFloat(pixels))
                NSGraphicsContext.restoreGraphicsState()
                let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
                try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name))
            }
        }
    }

    private static func drawIcon(_ size: CGFloat) {
        let tile = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * 0.1, dy: size * 0.1)
        let shape = NSBezierPath(roundedRect: tile, xRadius: size * 0.18, yRadius: size * 0.18)
        NSGradient(starting: NSColor(white: 0.30, alpha: 1), ending: NSColor(white: 0.08, alpha: 1))?.draw(in: shape, angle: -90)
        let remote = NSRect(x: size * 0.385, y: size * 0.18, width: size * 0.23, height: size * 0.64)
        let body = NSBezierPath(roundedRect: remote, xRadius: size * 0.075, yRadius: size * 0.075)
        NSGradient(starting: NSColor(white: 0.97, alpha: 1), ending: NSColor(white: 0.72, alpha: 1))?.draw(in: body, angle: -90)
        NSColor(white: 0.12, alpha: 1).setFill()
        let ring = size * 0.165
        NSBezierPath(ovalIn: NSRect(x: size / 2 - ring / 2, y: size * 0.595, width: ring, height: ring)).fill()
        let dot = size * 0.062
        for row in 0..<3 {
            for column in [-1.0, 1.0] {
                NSBezierPath(ovalIn: NSRect(x: size / 2 + column * size * 0.05 - dot / 2, y: size * (0.49 - 0.09 * Double(row)), width: dot, height: dot)).fill()
            }
        }
    }
}
