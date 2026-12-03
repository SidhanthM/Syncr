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
        // SYNCR_HITCH: the hitch recorder (hitch-hunt-v1), in debug builds only. An optimised build with it: `swift build -c release --product SyncrMac -Xswiftc -DSYNCR_HITCH`.
        // SYNCR_DEBUG_CONTROL: the debug control file and what only it drives (`DebugControl.swift`, `DebugSync.swift`, `NoteViewDebug.swift`), the
        // replay (`ReplaySource.swift`), the pointer trace, the latency figures, the fixed presentation modes and the debug members of the app's
        // own types, in debug builds only, so the shipped app (a release build, wrapped by `bundle.sh`) has none of it
        // (`check-release-symbols.sh`). The latency harness drives a release build through it and builds with `-Xswiftc -DSYNCR_DEBUG_CONTROL`.
        // All three targets below take both from `debugFlags`, so they agree on which members exist. The checks run as debug builds only.
        // The app is `SyncrMacKit` (its sources stay in `Sources/SyncrMac`, where the generators in `code/shared` write) and `SyncrMac`, the
        // entry point and main menu. What the other targets use is `package`.
        .target(name: "SyncrMacKit", dependencies: ["SyncrCore", .product(name: "SyncrCompanion", package: "companion")], path: "Sources/SyncrMac",
                swiftSettings: debugFlags),
        .executableTarget(name: "SyncrMac", dependencies: ["SyncrMacKit"], path: "Sources/SyncrMacApp", swiftSettings: debugFlags),
        // CLT does not ship XCTest or TestingMacros, so the checks are an executable.
        .executableTarget(name: "SyncrMacChecks", dependencies: ["SyncrMacKit", "SyncrCore", .product(name: "SyncrCompanion", package: "companion"),
                                                               .product(name: "SyncrCheckKit", package: "SyncrCheckKit")],
                          path: "Sources/SyncrMacChecks", swiftSettings: debugFlags)
    ]
)
