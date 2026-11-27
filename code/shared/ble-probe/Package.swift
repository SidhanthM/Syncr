// swift-tools-version:5.9
// Bluetooth ink v1, B.0 spike: a throwaway Mac receiver for the phone's BLE probe. Not part of the Syncr app.
import Foundation
import PackageDescription

// An unbundled binary needs a Bluetooth usage description, so the Info.plist is linked into the binary itself.
let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Info.plist").path

let package = Package(
    name: "BleProbe",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "BleProbe",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", plist]),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CoreWLAN"),
            ]
        ),
    ]
)
