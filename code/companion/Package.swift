// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SyncrCompanion",
    platforms: [.macOS(.v13)],
    products: [.library(name: "SyncrCompanion", targets: ["SyncrCompanion"]),
               .executable(name: "SyncrCompanionChecks", targets: ["SyncrCompanionChecks"]),
               .executable(name: "SyncrJudge", targets: ["SyncrJudge"]),
               .executable(name: "SyncrCompanionReplay", targets: ["SyncrCompanionReplay"])],
    // The check registry, for these checks and the Mac's (`code/mac`).
    dependencies: [.package(path: "../shared/SyncrCheckKit")],
    targets: [.target(name: "SyncrCompanion", resources: [.copy("Resources/patterns")]),
              // The fixtures' stand-in for the core's picture filter, for the checks and the replay. No product: the app cannot link it.
              .target(name: "SyncrReferenceInspector", dependencies: ["SyncrCompanion"]),
              .executableTarget(name: "SyncrCompanionChecks", dependencies: ["SyncrCompanion", .product(name: "SyncrCheckKit", package: "SyncrCheckKit"), "SyncrReferenceInspector"], resources: [.copy("Fixtures")]),
              .executableTarget(name: "SyncrJudge", dependencies: ["SyncrCompanion"]),
              .executableTarget(name: "SyncrCompanionReplay", dependencies: ["SyncrCompanion", "SyncrReferenceInspector"], resources: [.copy("Fixtures")])])
