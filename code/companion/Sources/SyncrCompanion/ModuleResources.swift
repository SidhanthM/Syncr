import Foundation

/// This module's resource bundle. A bundled app carries it in Contents/Resources, where the accessor SwiftPM's native build system
/// generates never looks (it tries the .app's root, where codesign allows nothing, and the build folder, and traps without either). So
/// that place is tried first; `Bundle.module` answers everywhere else, and is not touched when the first is there.
enum ModuleResources {
    static let bundle: Bundle = Bundle.main.resourceURL
        .flatMap { Bundle(url: $0.appendingPathComponent("SyncrCompanion_SyncrCompanion.bundle")) } ?? Bundle.module
}
