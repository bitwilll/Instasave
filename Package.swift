// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Savebox",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Savebox", targets: ["Savebox"]),
        .library(name: "SaveboxCore", targets: ["SaveboxCore"]),
    ],
    targets: [
        // Everything that does not need a window: models, the Instagram client,
        // the on-disk library and the backup engine. Foundation only, so it is unit-testable.
        .target(
            name: "SaveboxCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The app: SwiftUI interface plus the WebKit sign-in session.
        .executableTarget(
            name: "Savebox",
            dependencies: ["SaveboxCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SaveboxCoreTests",
            dependencies: ["SaveboxCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
