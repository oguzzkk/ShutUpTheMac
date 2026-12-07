// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ShutUpTheMac",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Güncellemeler: App Store dışı Mac uygulamalarının standart güncelleyicisi.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(name: "ShutUpCore", path: "Sources/ShutUpCore",
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "shutup", dependencies: ["ShutUpCore"], path: "Sources/shutup",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "ShutUpApp",
                          dependencies: ["ShutUpCore", .product(name: "Sparkle", package: "Sparkle")],
                          path: "Sources/ShutUpApp",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
