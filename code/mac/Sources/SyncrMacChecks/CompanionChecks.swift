import AppKit
import SyncrCore
import SyncrCompanion
import SyncrMacKit

@MainActor func companionCoreChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-companion-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = "# Thinking\nCafé 🦉 needs a cache.\nWhat if invalidation fails?\n"
    var id = "", marginID = ""
    do {
        let model = LibraryModel(folder: dir)
        id = try model.createNote(notebook: nil)
        var s = try editAndWait(model,id) { note in
            let sheet = try note.snapshot().sheets[0]
            _ = try note.submit(command: Command(operationId:newId(),dependencies:[sheet.creationOperationId],body:.marks(mutations:[.addText(markId:newId(),sheetId:sheet.id,role:.document,originX:0,originY:0,width:1600,text:original,style:TextStyle(size:.medium,colour:.ink))])))
            try check(CompanionStore.settings(try note.snapshot()).mode == .whenAsked,"new note defaults to When you ask")
            try CompanionStore.saveSettings(CompanionSettings(tell:"Be brutal",mode:.whenAsked,web:true,activeReader:"editor",colour:.green),note:note)
            try CompanionStore.apply([.margin(quote:"Café 🦉 needs a cache.",kind:"question",text:"What owns invalidation?"),.sources([Source(title:"Evidence",url:"https://example.com/cache")])],note:note,reader:"Editor",expectedText:original)
            try check(try note.snapshot().companionItems.allSatisfy { $0.authorId == note.agentAuthorId() },"agent authorship")
        }
        let margin = s.companionItems.first { if case .marginNote = $0.body { return !$0.tombstone }; return false }!
        marginID = margin.id
        try check(s.textBlocks[0].text == original,"agent margin never rewrites user text")
        let seq = s.localSequence, currentID = marginID
        s = try editAndWait(model,id) { note in
            try CompanionStore.apply([.margin(quote:"absent",kind:"flag",text:"must drop"),.reply(threadID:"unknown",text:"must drop")],note:note,reader:"Editor",expectedText:original)
        }
        try check(s.localSequence == seq,"unmatched passage and unknown thread do not write")
        s = try editAndWait(model,id) { note in
            try CompanionStore.setState(currentID,.pinned,note:note)
            try CompanionStore.userReply(currentID,text:"The owner invalidates.",note:note)
            try CompanionStore.apply([.reply(threadID:currentID,text:"What if it crashes?"),.reply(threadID:currentID,text:"How is recovery tested?")],note:note,reader:"Editor",expectedText:original)
        }
        try check(s.companionItems.filter { if case .threadMessage = $0.body { return !$0.tombstone }; return false }.count == 3,"thread messages have unique increasing order")
        s = try editAndWait(model,id) { note in
            let block = try note.snapshot().textBlocks[0]
            _ = try note.submit(command: NotebookController.command(block.head,.spliceText(markId:block.id,base:NotebookController.base(block.head),offset:0,delete:0,insert:"Above\n")))
        }
        let anchor = s.companionItems.first { if case .anchor = $0.body { return true }; return false }!
        guard case .anchor(.text(_,let start,let end,_), _) = anchor.body else { throw CheckFailure(description:"anchor") }
        try check(start == UInt32("Above\n# Thinking\n".utf8.count),"anchor follows Unicode text insertion above")
        s = try editAndWait(model,id) { note in
            let block = try note.snapshot().textBlocks[0]
            _ = try note.submit(command: NotebookController.command(block.head,.spliceText(markId:block.id,base:NotebookController.base(block.head),offset:start,delete:end-start,insert:"")))
        }
        try check(s.companionItems.contains { if case .anchor(.text(_,_,_,let detached), _) = $0.body { return detached }; return false },"passage deletion detaches margin")
        s = try editAndWait(model,id) { note in
            let user = try note.snapshot()
            _ = try note.submit(command:Command(operationId:newId(),dependencies:user.undoDependencies,body:.undo(targetOperationId:user.undoTarget!)))
        }
        try check(s.companionItems.contains { if case .anchor(.text(_,_,_,let detached), _) = $0.body { return !detached }; return false },"typing undo restores anchor without removing agent margin")
        let bytes = s.textBlocks[0].text
        s = try editAndWait(model,id) { note in
            let agent = try note.agentSnapshot()
            _ = try note.submitAgent(command:Command(operationId:newId(),dependencies:agent.undoDependencies,body:.undo(targetOperationId:agent.undoTarget!)))
        }
        try check(s.textBlocks[0].text == bytes,"agent undo never undoes user text")
        s = try editAndWait(model,id) { note in
            let agent = try note.agentSnapshot()
            _ = try note.submitAgent(command:Command(operationId:newId(),dependencies:agent.redoDependencies,body:.redo(targetOperationId:agent.redoTarget!)))
            var settings = CompanionStore.settings(try note.snapshot()); settings.mode = .off
            try CompanionStore.saveSettings(settings,note:note)
            try CompanionStore.apply([.margin(quote:"Above",kind:"flag",text:"Off must refuse")],note:note,reader:"Editor",expectedText:bytes)
        }
        try check(s.companionItems.filter { if case .marginNote = $0.body { return !$0.tombstone }; return false }.count == 1,"Off refuses adapter mutations")
        // An answer to words that were edited meanwhile still hangs in the same place.
        let asked = "Zero.\n\nOne two.\n\nThree.", two = ByteSpan(start: 7, end: 15)
        func moved(_ now: String) -> ByteSpan? { CompanionStore.moved(two, from: asked, to: now) }
        try check(moved(asked) == two, "moved: unchanged")
        try check(moved("A.\n\n" + asked) == ByteSpan(start: 11, end: 19), "moved: words above push it down")
        try check(moved(asked + " More.") == two, "moved: words below leave it")
        try check(moved("Zero.\n\nOne two. And.\n\nThree.") == two, "moved: words typed after it stay outside")
        try check(moved("Zero.\n\nOne, two.\n\nThree.") == ByteSpan(start: 7, end: 16), "moved: words typed inside it go with it")
        try check(moved("Zero.\n\nThree.") != nil && CompanionStore.moved(two, from: asked, to: "") == nil, "moved: cut out, the paragraph there; nothing in a blank note")
        s = try editAndWait(model,id) { note in
            var settings = CompanionStore.settings(try note.snapshot()); settings.mode = .whenAsked
            try CompanionStore.saveSettings(settings,note:note)
            try CompanionStore.apply([.margin(quote:"Above",kind:"flag",text:"Still here")],note:note,reader:"Editor",expectedText:bytes + " typed over since")
        }
        try check(s.companionItems.filter { if case .marginNote = $0.body { return !$0.tombstone }; return false }.count == 2,"an edit since the ask keeps the answer")
    }
    do {
        let model = LibraryModel(folder:dir)
        let s = try editAndWait(model,id) { _ in }
        try check(CompanionStore.settings(s).tell == "Be brutal" && CompanionStore.settings(s).colour == .green,"per-note settings survive reopen")
        try check(s.companionItems.contains { if case .marginNote(_,_,_,_,.pinned,_) = $0.body { return $0.id == marginID }; return false },"pinned thread survives fresh library")
        try check(s.companionItems.filter { if case .threadMessage = $0.body { return !$0.tombstone }; return false }.count == 3,"whole thread survives reopen")
    }
    print("Companion Mac adapter: OK (settings, Unicode anchors/detachment, sources, threads/reopen, separate history, Off)")
}

/// An old drawing's embed line reads as nothing. And the page image sent with a pass.
@MainActor func companionPageContextChecks() throws {
    let embed = "![[syncr-drawing:d]]", text = "Explain this flow.\n" + embed + "\n\nNext paragraph.\n"
    let styled = DocumentLayout.attributed(text), embedRange = (text as NSString).range(of: embed)
    for offset in embedRange.location..<NSMaxRange(embedRange) {
        let attributes = styled.attributes(at: offset, effectiveRange: nil)
        try check(attributes[.foregroundColor] as? NSColor == .clear && attributes[.link] == nil && attributes[.underlineStyle] == nil, "an embed line is not shown, nor a link (offset \(offset))")
    }
    // Context image uses this note's committed ink, cropped around the passage, never another note.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-companion-context-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let model = LibraryModel(folder:dir), id = try model.createNote(notebook:nil)
    let captured = try editAndWait(model,id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command:Command(operationId:newId(),dependencies:[sheet.creationOperationId],body:.marks(mutations:[.addText(markId:newId(),sheetId:sheet.id,role:.document,originX:0,originY:0,width:1600,text:"Explain this flow.\nNext paragraph.\n",style:TextStyle(size:.medium,colour:.ink))])))
    }
    try model.open(id:id)
    let channels = SampleChannels(x:[200,400],y:[350,350],pressure:[0.5,0.8],elapsedMs:[0,8],tilt:nil,orientation:nil)
    let mesh = try tessellateStroke(samples:encodeSamples(channels:channels),style:defaultStrokeStyle(brush:Brush(family:.pen,size:.medium,colour:.red)),transform:Affine(a:1,b:0,c:0,d:1,tx:0,ty:0))
    var pageData:Data?, finished = false
    Task { pageData = await CompanionPage.image(snapshot:captured,selection:ByteSpan(start:0,end:18),strokes:[DrawStroke(mesh:mesh,originX:0,originY:0,colour:.red,highlighter:false)]); finished = true }
    try spinMainLoop("companion page image", timeout: 15) { finished }
    let image = pageData.flatMap { NSBitmapImageRep(data:$0) }
    try check(image != nil && image!.pixelsWide <= 1280 && image!.pixelsHigh <= 720,"ink request image is bounded PNG")
    try check((pageData?.count ?? 0) < 4*1024*1024,"ink image below request limit")
    // In dark mode too the model is shown a light page, or dark ink would vanish into it.
    var dark:Data?, darkDone = false
    let appearance = NSApplication.shared.appearance
    NSApplication.shared.appearance = NSAppearance(named:.darkAqua)
    defer { NSApplication.shared.appearance = appearance }
    NSAppearance(named:.darkAqua)!.performAsCurrentDrawingAppearance {
        Task { dark = await CompanionPage.image(snapshot:captured,selection:ByteSpan(start:0,end:18),strokes:[]); darkDone = true }
    }
    try spinMainLoop("dark page image", timeout: 15) { darkDone }
    let corner = dark.flatMap { NSBitmapImageRep(data:$0) }?.colorAt(x:2,y:2)?.usingColorSpace(.sRGB)
    try check((corner?.brightnessComponent ?? 0) > 0.9,"the page picture is light in dark mode (\(String(describing:corner?.brightnessComponent)))")
    // Text below an answer or a drawing is drawn where the page shows it, so that ink keeps the words it was written beside.
    let next = ByteSpan(start:19,end:23), gaps = [0: CGFloat(900)]
    try check(abs(CompanionPage.region(snapshot:captured,selection:next,gaps:gaps).y - 740) < 100 && CompanionPage.region(snapshot:captured,selection:next).y == 0,"the picture is taken where those words are")
    func lowestWords(_ gaps:[Int:CGFloat]) throws -> Int {
        var data:Data?, done = false
        Task { data = await CompanionPage.image(snapshot:captured,selection:nil,strokes:[],region:CanvasRegion(x:0,y:0,width:1800,height:1800),gaps:gaps); done = true }
        try spinMainLoop("page picture", timeout: 15) { done }
        let picture = data.flatMap { NSBitmapImageRep(data:$0) }!
        return (0..<picture.pixelsHigh).last { y in stride(from:0,to:picture.pixelsWide,by:2).contains { (picture.colorAt(x:$0,y:y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 1) < 0.5 } } ?? 0
    }
    let scale = 0.4, shift = try lowestWords(gaps) - lowestWords([:])
    try check(abs(Double(shift) - 900 * scale) < 4,"and the words after a gap are drawn below it (\(shift))")
    print("Companion page context: OK (embed line holds its height, bounded ink PNG)")
}
