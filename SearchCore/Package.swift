// swift-tools-version:5.10
import PackageDescription

/// Platform-neutral core of the iOS app: models, provider clients, auth, thread storage and export.
/// Builds and tests on Linux (no Apple frameworks); the app target supplies the URLSession transport,
/// the Keychain store and the web sign-in sheet.
let package = Package(
    name: "SearchCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "SearchCore", targets: ["SearchCore"]),
    ],
    targets: [
        .target(name: "SearchCore", path: "Sources/SearchCore"),
        .testTarget(
            name: "SearchCoreTests",
            dependencies: ["SearchCore"],
            path: "Tests/SearchCoreTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
