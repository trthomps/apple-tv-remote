import FakeAppleTV
import Foundation

// Usage: fake-apple-tv [port]. Type a line to focus a text field containing it, or an empty line to dismiss it.
setvbuf(stdout, nil, _IOLBF, 0)
let port = CommandLine.arguments.dropFirst().first.flatMap(UInt16.init) ?? 0
let tv = try FakeAppleTV(port: port, log: { print($0) })
print("Listening. Run the app with TVREMOTE_DEBUG_HOST=127.0.0.1:\(tv.port)")
Thread.detachNewThread {
    while let line = readLine() { tv.setKeyboard(line.isEmpty ? nil : line) }
}
dispatchMain()
