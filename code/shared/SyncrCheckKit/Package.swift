// swift-tools-version: 5.9
import PackageDescription

// The check registry of `SyncrMacChecks` (`code/mac`) and `SyncrCompanionChecks` (`code/companion`): a package of its own, so
// neither depends on the other for it.
let package = Package(
    name: "SyncrCheckKit",
    platforms: [.macOS(.v13)],
    products: [.library(name: "SyncrCheckKit", targets: ["SyncrCheckKit"])],
    targets: [.target(name: "SyncrCheckKit")])
