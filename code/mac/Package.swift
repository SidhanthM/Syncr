// swift-tools-version: 6.0
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let debugFlags: [SwiftSetting] = [.define("SYNCR_HITCH", .when(configuration: .debug)), .define("SYNCR_DEBUG_CONTROL", .when(configuration: .debug))]
let package = Package(
    name: "SyncrMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "SyncrMac", targets: ["SyncrMac"])],
    dependencies: [.package(path: "../companion"), .package(path: "../shared/SyncrCheckKit")],
    targets: [
        .target(name: "syncr_coreFFI", path: "Native", sources: ["shim.c"], publicHeadersPath: "include"),
        .target(name: "SyncrCore", dependencies: ["syncr_coreFFI"], path: "Sources/SyncrCore",
                linkerSettings: [.unsafeFlags(["-L\(root)/Native", "-lsyncr_core", "-Xlinker", "-rpath", "-Xlinker", "\(root)/Native"])]),
        // SYNCR_HITCH (hitch recorder) and SYNCR_DEBUG_CONTROL (debug control, replay, traces, debug members) are debug-only,
        // so the shipped app has neither (`check-release-symbols.sh`). For release: `-Xswiftc -DSYNCR_HITCH` or
        // `-DSYNCR_DEBUG_CONTROL` (latency harness). All targets use `debugFlags`; checks run in debug only. `SyncrMacKit`
        // sources stay in `Sources/SyncrMac` for the `code/shared` generators; `SyncrMac` is entry point and menu.
        .target(name: "SyncrMacKit", dependencies: ["SyncrCore", .product(name: "SyncrCompanion", package: "companion")], path: "Sources/SyncrMac",
                swiftSettings: debugFlags),
        .executableTarget(name: "SyncrMac", dependencies: ["SyncrMacKit"], path: "Sources/SyncrMacApp", swiftSettings: debugFlags),
        // CLT does not ship XCTest or TestingMacros, so the checks are an executable.
        .executableTarget(name: "SyncrMacChecks", dependencies: ["SyncrMacKit", "SyncrCore", .product(name: "SyncrCompanion", package: "companion"),
                                                               .product(name: "SyncrCheckKit", package: "SyncrCheckKit")],
                          path: "Sources/SyncrMacChecks", swiftSettings: debugFlags)
    ]
)
