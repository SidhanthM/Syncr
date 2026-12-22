import AppKit
import SyncrMacKit

@main
@MainActor
final class SyncrMacApp: NSObject, NSApplicationDelegate {
    private let model = LibraryModel()
    private lazy var workspace = Workspace(model: model)
    private var controller: MainWindowController!

    static func main() {
        let app = NSApplication.shared
        let delegate = SyncrMacApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppPreferences.shared.applyAppearance()
        ThemeStore.shared.apply()
        #if SYNCR_HITCH
        HitchHunt.start()
        #endif
        controller = MainWindowController(model: model, workspace: workspace, menu: MainMenu.build)
        if AppPreferences.shared.values.restoreSession { workspace.restoreSession() }
        controller.show()
        #if SYNCR_DEBUG_CONTROL
        controller.debugAutoReplay()
        #endif
        if !waitingFiles.isEmpty { controller.importAndOpen(waitingFiles); waitingFiles = [] }
        // Explicit local-file import, using exactly the same copy-only path as File > Import.
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--import" {
            controller.importAndOpen(URL(fileURLWithPath: arguments[2]))
        }
    }

    /// Finder's double-click, Open With and a file dropped on the Dock icon: import (copy-only, like File > Import) and open.
    /// A file that arrives before the window exists is imported as soon as it does.
    private var waitingFiles: [URL] = []
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(DocumentFiles.isDocument)
        if let controller { controller.importAndOpen(files) } else { waitingFiles += files }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controller?.flushBeforeQuit { ok in DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: ok) } }
        return .terminateLater
    }
    /// Closing the window only hides it: Syncr runs on, with the phone link up, and the Dock icon brings the window back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller?.reveal()
        return true
    }
    func applicationWillTerminate(_ notification: Notification) { workspace.saveSession(); controller?.quit() }
}
