// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Vardek",
    // 14.4 is the first macOS where Vardek can have the kernel check the daemon before it runs (ADR 0004).
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(url: "https://github.com/swhitty/FlyingFox.git", exact: "0.26.2"),
    ],
    targets: [
        .target(name: "VardekIPC", path: "Sources/VardekIPC"),
        .testTarget(name: "VardekIPCTests", dependencies: ["VardekIPC"], path: "Tests/VardekIPCTests"),
        .target(
            name: "EdgeShellKit",
            dependencies: ["VardekIPC"],
            path: "apps/edge-shell/Sources/EdgeShellKit"
        ),
        .executableTarget(
            name: "EdgeShell",
            dependencies: ["EdgeShellKit", "VardekIPC"],
            path: "apps/edge-shell/Sources/EdgeShell"
        ),
        .testTarget(
            name: "EdgeShellKitTests",
            dependencies: ["EdgeShellKit", "VardekIPC"],
            path: "apps/edge-shell/Tests/EdgeShellKitTests"
        ),
        .target(
            name: "CIOHIDShim",
            path: "apps/edge-daemon/Sources/CIOHIDShim",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(
            name: "CIOAVShim",
            path: "apps/edge-daemon/Sources/CIOAVShim",
            linkerSettings: [
                .linkedFramework("IOKit"), .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreDisplay"),
            ]
        ),
        .target(
            name: "EdgeDaemonKit",
            dependencies: ["VardekIPC", .product(name: "FlyingFox", package: "FlyingFox"), "CIOHIDShim", "CIOAVShim"],
            path: "apps/edge-daemon/Sources/EdgeDaemonKit"
        ),
        .executableTarget(
            name: "LegacyKeyReader",
            dependencies: ["VardekIPC"],
            path: "apps/legacy-key-reader/Sources/LegacyKeyReader"
        ),
        .executableTarget(
            name: "EdgeDaemon",
            dependencies: ["EdgeDaemonKit"],
            path: "apps/edge-daemon/Sources/EdgeDaemon"
        ),
        .testTarget(
            name: "EdgeDaemonKitTests",
            dependencies: ["EdgeDaemonKit", "EdgeShellKit", .product(name: "FlyingFox", package: "FlyingFox")],
            path: "apps/edge-daemon/Tests/EdgeDaemonKitTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
