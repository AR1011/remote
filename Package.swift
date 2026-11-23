// swift-tools-version:6.0
import PackageDescription
// REMOTE_DEV_TOOLS: the test hooks (the helper logging pairing codes, SIGUSR1, RHOST_OPEN_PAIRING and
// RHOST_PAIR_LIFETIME, `Remote --pair-cli` and `--pairs allow`, codes in `--host-service` output, $TAILSCALE_CLI,
// REMOTE_PASTEBOARD and `Remote --pb-…`, RHOST_TEST_LOCKED_FILE).
// On in debug builds; release builds have them only with DEV_TOOLS=1 scripts/bundle.sh (for e2e-pairing.sh --bundle).
let v5: [SwiftSetting] = [.swiftLanguageMode(.v5), .define("REMOTE_DEV_TOOLS", .when(configuration: .debug))]
let package = Package(
    name: "remote",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/adam-fowler/swift-srp", exact: "2.4.1")],
    targets: [
        // Private CoreGraphics virtual-display interfaces (undocumented API).
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        .target(name: "Shared", path: "Sources/Shared", swiftSettings: v5),
        .target(name: "Pairing", dependencies: ["Shared", .product(name: "SRP", package: "swift-srp")],
                path: "Sources/Pairing", swiftSettings: v5),
        .target(name: "HostServiceAPI", dependencies: ["Shared", "Pairing"],
                path: "Sources/HostServiceAPI", swiftSettings: v5),
        .target(name: "Discovery", dependencies: ["Shared", "Pairing"],
                path: "Sources/Discovery", swiftSettings: v5),
        .executableTarget(name: "rhost", dependencies: ["CVirtualDisplay", "Shared", "Pairing", "HostServiceAPI", "Discovery"],
                          path: "Sources/rhost", swiftSettings: v5),
        .target(name: "RemoteUI", dependencies: ["Shared", "Pairing", "HostServiceAPI", "Discovery"],
                path: "Sources/RemoteUI", swiftSettings: v5),
        .executableTarget(name: "Remote", dependencies: ["Shared", "Pairing", "HostServiceAPI", "Discovery", "RemoteUI"],
                          path: "Sources/Remote", swiftSettings: v5),
        .executableTarget(name: "render-screenshots", dependencies: ["RemoteUI"],
                          path: "scripts/render-screenshots", exclude: ["render.sh"], swiftSettings: v5),
        .executableTarget(name: "pairing-selftest", dependencies: ["Shared", "Pairing", "HostServiceAPI"],
                          path: "Tests/pairing-selftest", swiftSettings: v5),
        .executableTarget(name: "discovery-selftest", dependencies: ["Shared", "Pairing", "Discovery"],
                          path: "Tests/discovery-selftest", swiftSettings: v5),
    ]
)
