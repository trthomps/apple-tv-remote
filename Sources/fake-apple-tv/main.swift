import AppKit
import CompanionKit
import FakeAppleTV

// Usage: fake-apple-tv [port]. Type a line to focus a text field containing it, or an empty line to dismiss it.
// A line that starts with * focuses a password field, and !drop closes every connection.
// !show and !song start playing something (!show2 the next episode), !stop ends it, and Play/Pause works.
setvbuf(stdout, nil, _IOLBF, 0)
let port = CommandLine.arguments.dropFirst().first.flatMap(UInt16.init) ?? 0
let tv = try FakeAppleTV(port: port, log: { print($0) })
print("Listening. Run the app with TVREMOTE_DEBUG_HOST=127.0.0.1:\(tv.port):\(tv.airPlayPort)")

func program(_ name: String) -> NowPlaying {
    let now = Date().timeIntervalSinceReferenceDate
    if name == "!song" {
        return NowPlaying(title: "A Song With a Title Much Too Long for the Remote", subtitle: "The Band — The Album", appID: "com.example.music",
                          appName: "Example Music", artwork: picture(.systemPink, .systemOrange), isPlaying: true, duration: 214, elapsed: 0, measuredAt: now)
    }
    let second = name == "!show2"
    return NowPlaying(title: second ? "Low Tide" : "The Lighthouse", subtitle: "Harbor Lights", season: 1, episode: second ? 5 : 4,
                      appID: "com.example.tv", appName: "Example TV", artwork: picture(second ? .systemGreen : .systemTeal, .systemIndigo),
                      isPlaying: true, duration: 3514, elapsed: second ? 0 : 941, measuredAt: now)
}

func picture(_ from: NSColor, _ to: NSColor) -> Data? {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    defer { NSGraphicsContext.current = nil }
    NSGradient(starting: from, ending: to)?.draw(in: NSRect(x: 0, y: 0, width: 200, height: 200), angle: -60)
    return bitmap.representation(using: .png, properties: [:])
}

Thread.detachNewThread {
    while let line = readLine() {
        if line == "!drop" { tv.disconnectClients() }
        else if line.hasPrefix("!show") || line == "!song" { tv.setNowPlaying(program(line)) }
        else if line == "!stop" { tv.setNowPlaying(nil) }
        else if line.hasPrefix("*") { tv.setKeyboard(String(line.dropFirst()), secure: true) }
        else { tv.setKeyboard(line.isEmpty ? nil : line) }
    }
}
dispatchMain()
