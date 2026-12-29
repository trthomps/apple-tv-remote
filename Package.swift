// swift-tools-version:6.0
import PackageDescription

// The protocol code lives in a package so it can be tested with `swift test`.
// The app and its Control Center extension are built from project.yml (see scripts/build-app.sh).
let package = Package(
    name: "CompanionKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CompanionKit", targets: ["CompanionKit"]),
        .executable(name: "fake-apple-tv", targets: ["fake-apple-tv"]),
    ],
    targets: [
        .target(name: "CompanionKit"),
        .target(name: "FakeAppleTV", dependencies: ["CompanionKit"]),
        .executableTarget(name: "fake-apple-tv", dependencies: ["FakeAppleTV"]),
        .testTarget(name: "CompanionKitTests", dependencies: ["CompanionKit", "FakeAppleTV"],
                    resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v5]
)
