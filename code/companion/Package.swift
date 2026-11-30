// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SyncrCompanion",
    platforms: [.macOS(.v13)],
    products: [.library(name: "SyncrCompanion", targets: ["SyncrCompanion"]),
               .library(name: "SyncrCheckKit", targets: ["SyncrCheckKit"]),
               .executable(name: "SyncrCompanionChecks", targets: ["SyncrCompanionChecks"]),
               .executable(name: "SyncrJudge", targets: ["SyncrJudge"]),
               .executable(name: "SyncrCompanionReplay", targets: ["SyncrCompanionReplay"])],
    targets: [.target(name: "SyncrCompanion", resources: [.copy("Resources/patterns")]),
              // The check registry, for these checks and the Mac's (`code/mac`).
              .target(name: "SyncrCheckKit"),
              .executableTarget(name: "SyncrCompanionChecks", dependencies: ["SyncrCompanion", "SyncrCheckKit"], resources: [.copy("Fixtures")]),
              .executableTarget(name: "SyncrJudge", dependencies: ["SyncrCompanion"]),
              .executableTarget(name: "SyncrCompanionReplay", dependencies: ["SyncrCompanion"], resources: [.copy("Fixtures")])])
