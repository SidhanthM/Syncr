// swift-tools-version: 6.0
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let package = Package(
    name: "SyncrMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "SyncrMac", targets: ["SyncrMac"])],
    dependencies: [.package(path: "../companion")],
    targets: [
        .target(name: "syncr_coreFFI", path: "Native", sources: ["shim.c"], publicHeadersPath: "include"),
        .target(name: "SyncrCore", dependencies: ["syncr_coreFFI"], path: "Sources/SyncrCore",
                linkerSettings: [.unsafeFlags(["-L\(root)/Native", "-lsyncr_core", "-Xlinker", "-rpath", "-Xlinker", "\(root)/Native"])]),
        // SYNCR_HITCH: the hitch recorder (hitch-hunt-v1), in debug builds only. An optimised build with it: `swift build -c release -Xswiftc -DSYNCR_HITCH`.
        // SYNCR_DEBUG_CONTROL: the debug control file and what only it drives (`DebugControl.swift`, `DebugSync.swift`, `NoteViewDebug.swift`), in
        // debug builds only, so the shipped app (a release build, wrapped by `bundle.sh`) has none of it. The latency harness drives a release
        // build through it and builds with `-Xswiftc -DSYNCR_DEBUG_CONTROL`. The checks always have it.
        .executableTarget(name: "SyncrMac", dependencies: ["SyncrCore", .product(name: "SyncrCompanion", package: "companion")], path: "Sources/SyncrMac",
                          swiftSettings: [.define("SYNCR_HITCH", .when(configuration: .debug)), .define("SYNCR_DEBUG_CONTROL", .when(configuration: .debug))]),
        // CLT does not ship XCTest or TestingMacros. Compile the viewer model and renderer
        // alongside standalone checks instead; these source symlinks have a single owner.
        .executableTarget(name: "SyncrMacChecks", dependencies: ["SyncrCore", .product(name: "SyncrCompanion", package: "companion")], path: "Sources/SyncrMacChecks",
                          swiftSettings: [.define("SYNCR_HITCH", .when(configuration: .debug)), .define("SYNCR_DEBUG_CONTROL")])
    ]
)
