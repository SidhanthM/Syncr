import SyncrCheckKit

/// All checks in full-run order. Multi-check files keep a `…Suite`; the rest are listed here. A group is its flag (`--link`).
@MainActor let allChecks: [Check] = [
    [
        Check("notebook.logic") { try notebookLogicChecks() },
        Check("notebook.markdown-mapping") { try markdownMappingChecks() },
    ],
    notebookCoreSuite,
    [
        Check("companion.core") { try companionCoreChecks() },
        Check("companion.off", "companion-off") { try companionOffChecks() },
        Check("companion.off-in-flight", "companion-off") { try companionOffInFlightChecks() },
        Check("companion.page-context") { try companionPageContextChecks() },
        Check("companion.images") { try noteImageChecks() },
        Check("companion.v2", "companion-v2") { try companionV2Checks() },
        Check("notebook.round2", "round2") { try notebookRound2Checks() },
    ],
    editorSuite,
    hardeningEditorSuite,
    [Check("ink.rules", "ink") { try inkChecks() }],
    [
        Check("ink-page.keeps-words", "ink-page") { try inkKeepsWordsChecks() },
        Check("ink-page.old-note", "ink-page") { try inkOldNoteChecks() },
        Check("ink-page.random", "ink-page") { try inkRandomChecks() },
        Check("ink-page.two-devices", "ink-page") { try inkTwoDeviceChecks() },
        Check("ink-page.cost", "ink-page", inFullRun: false) { try inkLiftCost() },
        Check("ink-page.caret-typing", "ink-page") { try inkCaretTypingChecks() },
        Check("ink-page.caret-delete", "ink-page") { try inkCaretDeleteChecks() },
        Check("ink-page.caret-layout", "ink-page") { try inkCaretLayoutChecks() },
    ],
    inkEditSuite,
    [
        Check("pad-bar", "pad-bar") { try padToolBarChecks() },
        Check("files.import-copies") { try importCopiesLeaveSourcesAlone() },
        Check("files.types", "file-types") { try fileTypeChecks() },
        Check("render.viewport-pixels") { try viewportAndOffscreenMeshPixels() },
        Check("render.newer-copies") { try newerCopiesAndCancelledLoads() },
        Check("render.coverage") { try rendererCoverageOverlapAndReuse() },
        Check("render-reload.pixels", "render-reload") { try renderReloadPixelChecks() },
        Check("render-reload.uploads", "render-reload") { try renderReloadUploadChecks() },
        Check("render-reload.interrupt", "render-reload") { try renderReloadInterruptChecks() },
        Check("render-reload.cost", "render-reload", inFullRun: false) { try renderReloadCost() },
        Check("workspace.notebooks") { try notebookWorkspaceChecks() },
        Check("hotkeys", "hotkeys") { try hotkeyChecks() },
        Check("hotkeys.text", "hotkeys") { try textKeyChecks() },
        Check("settings.margin-layout", "settings") { try marginLayoutChecks() },
        Check("settings.note-geometry", "settings") { try noteGeometryChecks() },
        Check("settings.window", "settings") { try settingsChecks() },
        Check("settings.return-key", "settings") { try returnKeyChecks() },
        Check("settings.themes", "settings") { try themeChecks() },
        Check("settings.companion-inline", "settings") { try inlineCompanionSettingsChecks() },
        Check("settings.companion-pi-ai", "settings") { try piAISettingsChecks() },
        Check("canvas.rules", "canvas") { try canvasChecks() },
        Check("canvas.opening", "canvas") { try canvasOpeningChecks() },
        Check("canvas.workspace", "canvas") { try canvasWorkspaceChecks() },
        Check("canvas.render", "canvas") { try canvasRenderChecks() },
        Check("workspace.switcher-and-commands") { try switcherAndCommandChecks() },
        Check("workspace.read-only-and-session") { try readOnlyAndSessionChecks() },
    ],
    noteViewSuite,
    liveInkSuite,
    companionSketchSuite,
    companionPageSuite,
    [
        Check("wet-cost.removed-strokes", "wet-cost") { try removedStrokesChecks() },
        Check("wet-cost.short-stroke") { try wetCostReport(samples: 2_400) },
        Check("wet-cost.long-stroke", "wet-cost", inFullRun: false) { try wetCostReport() },
    ],
    hitchSuite,
    linkSuite,
    bluetoothLinkSuite,
    [
        Check("pad-session.through-controller", "pad-session") { try padThroughControllerChecks() },
        Check("pad-session.session", "pad-session") { try padSessionChecks() },
    ],
    pairingSuite,
    pointerSuite,
    commandRouterSuite,
    fixedPagesSuite,
    companionRequestSuite,
    companionAgentSuite,
    hardeningMacSuite,
    [
        Check("art.pen-glyphs") { try penGlyphChecks() },
        Check("art.sticky-title") { try stickyTitleChecks() },
        Check("art.scrollbar", "scrollbar") { try scrollBarChecks() },
        Check("art.code-highlight") { try codeHighlightChecks() },
        Check("art.code-highlight.editors") { try codeHighlightEditorsChecks() },
        Check("draw-type", "draw") { try drawTypeChecks() },
        Check("draw-mode", "draw") { try drawModeChecks() },
        Check("draw-mode.cursor-ink", "draw") { try cursorInkChecks() },
    ],
].flatMap { $0 }

/// The hitch recorder's checks, in builds that have it.
#if SYNCR_HITCH
@MainActor private let hitchSuite: [Check] = [
    Check("hitch.analysis", "hitch") { try hitchChecks() },
    Check("hitch.pen-path-recording", "hitch") { try penPathRecordingChecks() },
]
#else
@MainActor private let hitchSuite: [Check] = []
#endif
