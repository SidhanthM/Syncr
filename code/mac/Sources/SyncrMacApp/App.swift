import AppKit
import SyncrCompanion
import SyncrMacKit

@main
@MainActor
final class SyncrMacApp: NSObject, NSApplicationDelegate {
    private let model = LibraryModel()
    private lazy var workspace = Workspace(model: model)
    private var controller: MainWindowController!

    static func main() {
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 300])
        let app = NSApplication.shared
        let delegate = SyncrMacApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: "syncr.adoptedOldKeys") {
            Task.detached(priority: .utility) {
                if (try? PiAIKeychain().adoptOldKeys()) != nil {
                    UserDefaults.standard.set(true, forKey: "syncr.adoptedOldKeys")
                }
            }
        }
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

    /// Double-click, Open With, Dock drop: import (copy-only) and open. Files arriving before the window wait for it.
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
