## A sign left open is answered (2026-12-28)

- `RequestInput.mustAnswer`: set on a `.pause` begun by `?` or `=`. When drawing (`ink`) is available, the first look still runs to pick drawing or words and ignores `quiet`; when `ink` is nil, the first look is skipped and the answer runs directly.

## Speaking up, and writing beside an answer (answers-v1, 2026-12-24)

- `PauseRule.due(Moment) -> Began?` (`question`, `sum`, `noticed`; nil is silence) and `PauseRule.nothingToSay(_:after:spoke:)`, with the cases in `code/shared/companion/pause-v1.json`. A host asks it, then sends `.pause`; `Began` is what it stores on the anchor.
- `CompanionEngine.activity(at:)` no longer cancels what was asked for. It drops a `.pause` pass that has not started to write. A host's Stop or Cancel is `cancel()`.
- A drawing of a `.pause` pass is one request: no backup, no retry, no check to ask a route again.
- `RequestInput.writingPNG`: one PNG of the new handwriting, at most 768 px (`writingSide`), sent to the first look only. A note of ink alone can be read with it (`pagePNG` still goes to the answer).
- `TriggerMachine.tick` waits 2.5 s, not 3, before a read. `pauseDue` is gone: a host asks `PauseRule`.

## The day's limit (answers-v1, 2026-12-24)

- `BudgetMeter.unlimited` (off by default; a meter saved without it reads as off and keeps today's count): `reached` is then never true. `CompanionEngine.setLimits(tokens:requests:unlimited:)`.
- Passes Syncr begins by itself (`.pause`) stop at half of either limit: `reached(byItself:)`, `selfTokens`, `selfUnmetered`, `record(_:day:byItself:)`. It is checked before each request such a pass makes. What is asked for is held to the whole limit only.

## The drawing language (drawing-language v1, 2026-12-23)

Drawings are lines of the core's drawing language, so nothing is held to a schema and there are no kinds of drawing.

- `InkSupport(prompt: String, queryBuilder:, reader:)`: one prompt for a drawing and for marks on handwriting, and the builder is required. Removed: `schema`, `marksPrompt`, `marksSchema`, and with them `StreamRequest.schema` and `AgentRequest.schema`.
- `SketchQueryRequest(title:markdown:selection:instruction:earlier:)`: `clusters` (the host's own drawing request has them) and `preferredFrame` are gone. `RequestInput.preferredFrame` is now `earlier`, the lines of the drawing this one changes.
- `InkEvent.Kind` is `say`, `drawn`, `room`, `done`, `refused`, `hedging`, `restart`. Removed: `header`, `skeletonReady`, `step`, `callout`.
- `EngineOutput.sketchBrief(about:)` and `ParsedStreamEvent.sketch(about:)` lose the frame.
- `ModelSettings.ink` defaults to `answer`. `InkDeadlines` defaults: hedge 10 s, first byte 20 s. A backup or retry uses the same model as the first request, and a drawing is told the effort words are (Claude Sonnet 5.6 refuses thinking turned off).
- Traces: `ink_skeleton` and the `ink_frame` fact are gone. `SYNCR_PI_STRICT` is gone.
- A finished drawing whose stream stays open is no longer kept: nothing says it is finished, so it stalls like any other.

# v2 additive API (engine)

Existing `CompanionProvider.send`, `CompanionRequest`, tools, `CompanionSession`, and primitive drawings remain source-compatible.

Public v2 entry points (implemented in corresponding Swift files):
- `CompanionProvider.stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error>`; default implementation fails explicitly for old providers. `cancelStream()` / `shutdown()` default no-op. Built-in providers implement streaming.
- `StreamRequest(model:input:purpose:patterns:)`, `StreamPurpose.answer / gate / repair`, stable `system`, `prefix`, `context`, `changed`, `images`, `wirePreview`; `NoteImage` carries id, MIME, bytes. `RequestInput` gains `images` with an empty default (also accepted by its initializer); `attachments` includes those plus any page PNG. Both v1 and v2 built-in routes send the actual attachments, while previews contain only summaries.
- `CompanionEngine(provider:models:inspector:stateFolder:budget:)` actor, one per note. `configure(mode:unpinnedNotes:)`, `activity(at:)`, `idleActivity(at:)`, `events(for:at:confirmedBudget:)`, `cancel()`, `shutdown()`, `meter()`, `setLimits(tokens:requests:)`, async `setModels(_:)` (cancels the prior pass), `lastRequest`. `EngineEvent.ask(RequestInput) / reply(RequestInput) / pause(RequestInput)` inputs. Async output (`EngineOutput`): `.firstToken`, `.textPreview(StreamTextPreview?)`, `.item(StreamItem)`, `.pictureStep(id:svg:step:)` provisional, `.pictureReplace(id:svg:findings:)` (nil = remove preview; display any `fallback` finding beside existing prose, without adding another read-along margin), `.usage`, `.gate`, `.finished`, `.cancelled`, `.failed`. `StreamTextPreview` has `quote: String?`, `threadID: String?`, `kind`, `text`; nil clears the provisional margin/reply. It is emitted only after a complete valid routing prefix and never stored. Hosts discard provisional text/steps on cancellation. Complete `.item`s are storage candidates, **staged until `.finished`**; `.failed` may commit a complete valid prefix, `.cancelled` discards all staged additions from that pass. This is required for byte-for-byte note preservation when typing cancels. Engine never writes note content.
- `StreamItem` plain values: `.quiet`, `.margin(quote:kind:text:)`, `.picture(id:quote:title:svg:)`, `.reply(threadID:text:)`, `.sources([Source])`. Quotes must resolve in request; reply IDs must exist. `ItemStreamParser` incremental strict framing. Call `finish(emit:)` after a successful provider terminal event: EOF is accepted as the last record delimiter (models omit a trailing LF). Plain `finish()` only validates already LF-delimited records.
- `PictureInspector: Sendable`: `filter(svg:) throws -> String`, `displayList(svg:) throws -> PictureDisplayList`. Host implements with core; `PictureDisplayList`/`PictureStep`/`PictureDrawItem` are core-independent plain Codable values. Draw items include optional `bounds`, linear `transform`, `font`, `baseline`, `strokeWidth`, `closed` with default nil, preserving source compatibility. Copy core bounds/transforms for rotated text; arrowheads may be inferred after marker flattening. `PictureCheck.inspect(_:commentary:) -> [PictureFinding]`. See README for thresholds.
- `PatternBook.all`, `.closest(to:limit:additional:)`; twelve bundled SVG patterns. `.addPinned(svg:description:tags:at:inspector:)` and `.loadPinned(at:)` store only checked user-selected pictures in host app state; 100 entries/3 MiB, deduplicated. Engine includes those if stateFolder is supplied. `ModelSettings.defaults(from:)` selects only IDs in the provider catalog. `ProviderModel` gains optional `inputCost`/`outputCost` (default nil); Codex populates them. Gate uses lowest listed positive combined cost, or small-family ranking; answer uses strongest-family/latest-version ranking. On this catalog: GPT-6 Luna / GPT-6.1 Sol. Gate and answer are separately user-configurable.
- `LocalDecisionLog` JSONL in host-supplied app state, `recordFeedback(action:passage:itemID:)`; actions dismiss/pin/addToNote. Never stores credentials or image bytes.
- `CodexCLIProvider.stream` / `streamPreview` provide the existing native Web/absent-pi fallback, consuming agent-message JSON records (item-level, not guaranteed token streaming). `CodexProvider.stream` selects it for Web; all regular signed-in passes use persistent pi.
- Legacy `wirePreview` methods now substitute image summaries, and `CompanionSession.lastRequest.pagePNG` is nil to avoid persisting bytes in last-request logs; the user/wire strings include image size/hash.
- `RequestInput` decoding is backward-compatible when the new images field is absent.
- `CodexProvider(executable:trace:)` accepts an optional credential-free RPC trace callback. It omits prompts, images, message snapshots and errors; intended for marked smoke exchanges only.
- `JudgmentCase`, `JudgmentRunner`, `JudgmentResult` expose injectable scoring; the CLI supports offline recordings/replay and an external core inspector.
- `swift run SyncrJudge` defaults to offline recorded judgment; `--route codex --live-manual` opts into signed-in baseline. See README.

Streaming pictures are not enabled for storage without a production inspector. A rejected/check-failing picture falls back to words; the host need not link the core into this package.

## Speed round (companion-speed, 2026-11-22)

- `CompanionEngine(..., trace: TraceSink? = TraceSink.fromEnvironment())`: opt-in stage trace. Off unless a sink is given or `SYNCR_COMPANION_TRACE=<file>` is set; then one JSON line per pass: stage times in milliseconds since `ask` (`started`, `answer.request_built`, `answer.provider_start`, `answer.child_ready`, `answer.prompt_sent`, `answer.first_record`, `answer.first_text`, `answer.first_byte`, `text_shown`, `picture_step_parsed`, `picture_step_shown`, `done`, and the same under `gate.` / `repair.`) and a few short facts (`answer.cold` 1 when the provider process had to be started, `answer.promptBytes`, `step.filter_ms`, `step.check_ms`, `outcome`). Fixed names, numbers only: never prompt, note or answer text.
- `StreamRequest.trace` (set by the engine) lets a provider mark its own stages.
- `CompanionProvider.warmUp()` (default no-op): start the provider's process before an ask. The engine calls it on `configure` (unless Off), on every `activity`, and after a cancel. `CodexProvider` starts `pi` and resets its session in the background, off the caller's thread.
- `RequestInput.pictures` (default true, absent in old JSON = true): false leaves the picture protocol, house style and examples out of the prompt (about 5 KB). Hosts with pictures off should set it.
- `CompanionRequest.validate(_:)`: the request limits alone; the streaming path no longer builds the v1 prompt just to check them.
- A picture step is shown as soon as the filter passes it; the geometry check runs beside the stream and takes the step back (`pictureReplace(nil)`) if it fails. The final check and repair are unchanged.
- `swift run SyncrCompanionReplay`: the replay harness (README, "Speed").
- `SYNCR_CODEX_THINKING=off|minimal|low|medium|high` (default `low`): pi's reasoning level for every pass, to try whether less reasoning gets the first words out sooner. Not exposed in settings.
- pi's `new_session` was measured to put its thinking level back to `medium`, so the provider re-sends its settings after every reset; a pass on a fresh, already-configured child sends nothing before the prompt.

## Sketch trial removed (cleanup-files, 2026-11-29)

- Removed public API: `SketchRenderer.savePNG(_:to:)`, `SketchRenderer.contactSheet(_:at:)`, `SketchTrial.prompts` and `ClaudeProvider.readingDefault`. Only the removed `SyncrSketchTrial` executable (and one companion check) used them; the Mac app does not. `SketchRenderer.image(_:through:scale:style:)` stays.
- The `SyncrSketchTrial` product and target are gone from `Package.swift`.

## Check registry moved (structure-latency-v1, 2026-11-30)

- This package no longer exports the `SyncrCheckKit` library product (the check registry). It is a package of its own in `code/shared/SyncrCheckKit`, with the same product and module name; depend on it there. `SyncrCompanion`'s API is unchanged.

## v1 removed (cleanup-v2, 2026-12-02)

The Mac now asks about handwriting through `CompanionEngine`, so the one-shot v1 path is gone. Everything above that names it is history.

- Removed: `CompanionSession`, `RequestRecord`, `CompanionRequest`, `ProviderResponse`, `ValidatedTool`, `ToolValidator`, `ToolSchemas`, `Drawing`, `DrawingStep`, `Primitive`, `Point`, `SketchRenderer` (with it the package's last AppKit import), `RecordedProvider`, `MarginLayout`, `MarginLine`, `MarginPosition`, `ClaudeProvider.askingDefault`.
- Removed from `CompanionProvider` and its implementations: `send(_:)`, `wirePreview(_:)`, and with them `ClaudeProvider.body`/`decode`, `CodexCLIProvider.decode`. `stream(_:)` no longer has a default: every provider implements it. `CodexProvider.command(_:_:timeout:)` loses its `input` and `cwd` parameters.
- `CompanionRequest.validate(_:)` is now `RequestInput.validate()`.
- `RequestInput.isInkOnly`: empty `markdown` with a `pagePNG`. Such a request uses `StreamRequest.inkInstructions` (no examples), and its margin headers carry `region` in place of `quote`, parsed to the new `StreamItem.canvasMargin(region:kind:text:)`. `StreamItem.isMargin` covers both margin cases.
- `ResponsePlan.additions(_:markdown:threadIDs:readingAlong:unpinnedNotes:pageRegion:)` takes the engine's `[StreamItem]` (attaching each `.sources` to the note or reply before it). `PlannedAddition.drawing` is gone and `.picture(span:title:svg:)` is new; filtering the SVG and the pictures preference stay with the host.
- `CanvasRegion` keeps its shape (moved to `Models.swift`).
- `JudgmentCase`, `JudgmentObservation`, `JudgmentMeasure`, `JudgmentResult` and `JudgmentRunner` moved to the `SyncrJudgment` target (not a product): `SyncrJudge` and the checks import it.
- `PictureCheck.glyphWidth` (0.55) is the one estimate of a label's width, used by the check without bounds (was 0.6) and named in the answer prompt.


## Thinking level after the model (companion-ink-v1, 2026-12-08)

- No API change. `set_model` puts pi's thinking level back to its default (`medium`), and a warm ask sent `set_model` alone, so passes asked for `low` but ran at `medium`. The provider now awaits `set_model` and then sends `set_thinking_level`, on every path. A live figure taken before this describes `medium`.
- A traced pass (`StreamRequest.trace` set) writes `get_state` just ahead of the prompt, without waiting for it, and records `answer.thinking` (pi's level in effect).
- `SyncrCompanionReplay --asks` runs the authored asks through the engine for the latency sheet (README, "Speed").

## Antigravity route (companion-ink-v1, 2026-12-08)

- New `AntigravityProvider(executable:)` (README, "Routes"), with `effort`, `installCommand` and `locateAgy()`.
- `CompanionProvider.warmUp()` is now `warmUp(model:)`: a provider that starts one process per model needs to know which. The engine passes the answer model.
- `ModelSettings.defaults(from:)` prefers `hydrogen` for the gate and `neon`, then `carbon`, for answers, ahead of the other families.
- `SyncrCompanionReplay --asks` takes `--route antigravity` and `--model <id>`, and its table gains input and cached tokens.
- Requests with pictures on this route go through `agy acp` (no API change; README, "Routes").

## No SVG pictures (companion ink v1, slice R, 2026-12-08)

- Removed: `PictureInspector`, the `Picture*` display-list and finding types, `PictureCheck`, `PatternBook`/`PicturePattern` and the bundled patterns, `StreamItem.picture`, `ParsedStreamEvent.pictureStart/pictureStep`, `EngineOutput.pictureStep/pictureReplace`, `CompanionStep.sketching/checking/fixing`, `PlannedAddition.picture`, `StreamPurpose.repair`, `StreamRequest.prefix` and its `patterns:` argument, `RequestInput.pictures`, `CompanionEngine`'s `inspector:`, `LocalLogEntry.findings`, the trace's picture stages, the `SyncrReferenceInspector` target.
- `ItemStreamParser` drops a drawing a model writes anyway (README, "Response framing").
- The package has no resources now, so there is no resource bundle to ship. A `companion-patterns.json` an earlier build wrote to app state is left alone and never read.

## Ink (companion ink v1, slice 2)

The package stays free of the core: the app hands in `InkSupport` and gets events back.

```swift
public struct InkSupport: Sendable {
    public var prompt: Data   // ink_prompt().bytes, sent unchanged
    public var schema: Data   // ink_schema().bytes, sent unchanged
    public var reader: @Sendable (RequestInput) throws -> any InkReader   // one new reader per ink item; a throw is a refusal
    public init(prompt:schema:reader:)
}
public protocol InkReader: Sendable {
    func feed(_ bytes: Data) -> [InkEvent]
    func finish() -> [InkEvent]   // the bytes ended: [] if the item had closed, else [.refused]
}
public struct InkEvent: Sendable {
    public enum Kind: Sendable, Equatable { case skeletonReady, step, callout, done, refused(String) }
    public var kind: Kind
    public var payload: (any Sendable)?   // the app's own (strokes); never looked into
    public init(_ kind: Kind, payload: (any Sendable)? = nil)
}
```

- `CompanionEngine.events(for:at:confirmedBudget:ink:)`: `ink:` is per pass (default nil: no drawing), so the reader closure can capture where this ask's sketch goes. It runs on the engine's actor, not MainActor: capture the layout before the call.
- `EngineEvent.sketch(RequestInput)`: needs `ink`. Set `selection` to the passage and `instruction` to the user's words, or `""`.
- `EngineOutput.ink(item: Int, event: InkEvent)`: `item` is always 0 (a pass draws at most one). In stream order with the other outputs.
- `CompanionEngine.prepareSketch()`: call when a Sketch looks likely (a selection is made, the command is opening). Starts the ink model's process; unused, it retires on the idle rule. Nothing else keeps one.
- An `.ask` or `.reply` given `ink:` may draw **after** its words: `.item`s, then `.ink` events, then `.finished`, one transaction. The reader factory then gets the ask's `RequestInput` with `instruction` set to the answer's one-line brief.
- `.firstToken` is sent once per pass.
- `ModelSettings.ink` (init parameter, default = `gate`; older JSON without it decodes).
- Transaction rule: stage an item's strokes until `.finished`. On `.refused`, drop that item's. On `.cancelled`, drop all. On `.failed`, only an item that reached `.done` may be committed.
- `CompanionProvider.carriesInk(_:)` (default true): false for native Codex, whose sketches are answered in words. `StreamPurpose.ink`, `StreamRequest(model:input:purpose:ink:)` and `StreamRequest.schema` are what providers see; `ParsedStreamEvent` gains `sketch(about:)`.
- Trace stages `sketch_brief`, `ink_skeleton`, `ink_strokes` (first event with a payload), `ink_done`, and the fact `ink_fallback`.
- **Hosts must add a `case .ink` arm** wherever they switch over every `EngineOutput` (the Mac's `CompanionController.handle`, twice).

## Sketch over handwriting (companion ink v1, slice 5)

- `RequestInput.clusters: [Int]` (default empty; set it after `init`): the numbers of the core's `stroke_clusters`, as tagged in `pagePNG`, which is then the tagged crop. At most 24, and refused without a picture. The engine writes the `Tagged clusters: m1, m2` line.
- `.sketch` with clusters: for handwriting alone pass `markdown: ""`, and set `pageRegion` to what the crop shows (a refused sketch is answered with region margin notes). If the loop also holds typed text, pass the note and `selection`.
- Without clusters nothing changes: a sketch carries no picture.
- Trace fact `ink_frame`: `graph`, `grid`, `axes` or `canvas_anchor`.
- `CodexProvider.carriesInk` no longer says no to Web asks, so they may end with a sketch brief.

## Split prompts & parallel Ask+Sketch (companion ink v1 refactor)

- `InkSupport` gains optional `marksPrompt: Data?` and `marksSchema: Data?` (default `nil`): when `!input.clusters.isEmpty`, `StreamRequest` sends the lean `canvas_anchor` prompt and schema instead of the full diagram prompt.
- `CompanionProvider.supportsConcurrentStreams` (default `false`; `true` on `OpenAIProvider`, `ClaudeProvider`, `AntigravityProvider`): when the Ask model emits a line-1 `{"type":"sketch","about":"..."}` brief, `CompanionEngine` launches the ink request concurrently while words continue streaming (and warms `models.ink` immediately on serial providers).
- `OpenAIProvider` and `ClaudeProvider` send the host's schema bytes unchanged (`SchemaSplice`), so property order is kept; Claude's copy has `minItems`/`maxItems` cut from the text.
- A Claude turn that stops early says why (refused, or cut off at the length limit). `pause_turn` is continued up to five times, and `.usage` is sent once, summed.


## pi-ai sign-in route

- `PiAIProvider(store: any PiAICredentialStore = PiAIKeychain()): CompanionProvider`: any pi-ai provider through the Node helper. Make one per engine; they share one helper. Model IDs are `provider/model`; `supportsConcurrentStreams` is true.
- Sign-in: `providers() async throws -> [PiAIProviderInfo]` (offered), `signedInProviders() throws -> [String]`, `signIn(provider:method:) -> AsyncStream<PiAISignInEvent>` (`openURL`, `deviceCode`, `prompt`, `promptClosed`, `message`, then `done` or `failed`; dropping the stream cancels), `answer(_:with:)`, `signOut(provider:) async throws`.
- `signInState()` is "Signed in with pi-ai (…)", "Not signed in to any pi-ai provider", or why Node cannot be used.
- `models()` lists only models that take pictures. `PiAIPrompt` and `PiAIPrompt.Option` have public initialisers, for a host's fake sign-in.
- `PiAICredentialStore` (read, write, delete, list, deviceID) and `PiAIKeychain`. `PiAIProvider.locateHelper()`: the app's `Resources/companion-helper`, else the source tree's.
- `CompanionEngine` no longer calls `cancelStream()` after a refused sketch on a route with `supportsConcurrentStreams`: dropping the sketch's stream ends it, and the call ended a parallel answer as well.

## Draw v2 (companion draw v2)

Added:

- `RequestInput.noteTitle`, `RequestInput.preferredFrame`: `String`, default `""`, optional in old JSON; also the initializer's last two arguments.
- `SketchQueryRequest { title, markdown: String; selection: ByteSpan?; clusters: [Int]; instruction, preferredFrame: String }` and its memberwise `init`.
- `InkSupport.queryBuilder: (@Sendable (SketchQueryRequest) throws -> (context: String, changed: String))?`, default nil; also an `init` argument before `reader:`. `instruction` is trimmed and empty when it is blank or the default one. A throw is the refusal "Select some typed text to sketch.".
- `InkDeadlines { hedge, firstByte, stall: Double; attempts: Int }` (6, 12, 12, 2), `CompanionEngine.inkDeadlines` (read) and `setInkDeadlines(_:)`.
- `TraceSink.note(purpose: String, ms: [String: Double], facts: [String: String] = [:])`. All file sinks now share one lock.

Changed:

- **`InkEvent.Kind.restart`** is new: the host drops every stroke of the item and waits for a new `skeletonReady`. An exhaustive switch over `Kind` no longer compiles; code that only forwards the payload compiles and must still handle it (`restart` carries none).
- `ParsedStreamEvent.sketch(about:)` is now `.sketch(about:frame:)`.
- The sketch of a brief is asked `Draw: <about>` (on one line, 512 characters at most).
- An Ask or reply with `InkSupport` warms the ink model as it starts.
- A sketch makes up to two requests (README, "Ink"), each metered; requests in flight count when the second is decided.
- A cancelled or failed pass cancels its parallel sketch at once.
- `SYNCR_PI_STRICT=1` sends the ink schema on the pi-ai route (README, "Routes").

## Sketch wait v1

Added:

- `EngineOutput.sketchBrief(about:frame:)`: an Ask or reply said a sketch follows and what of; once per pass, before the ink model is asked. `frame` is empty when none was asked for.
- `InkEvent.Kind.header`: what the item is so far (the reader's payload, untouched), before `skeletonReady`; the newest replaces the others.
- `InkEvent.Kind.hedging`: no byte at `InkDeadlines.hedge`, and a second request has just been started (never on a serial route or past the budget).
- `CompanionEngine.dropSketch()`: the pass in flight keeps its words and draws nothing more. A drawing being asked for is cancelled (metered as any cancelled request), one not yet asked for is never asked, and no `.ink` event follows. An answer that was only a brief is still asked again in words. Nothing happens with no pass.

Changed:

- **`InkEvent.Kind.restart` is sent on every new attempt after a stall**, also when nothing had been shown. It means: drop every stroke and header of the item.
- Exhaustive switches over `EngineOutput` and `InkEvent.Kind` no longer compile.

## Antigravity route removed (cleanup-v3, 2026-12-21)

Removed: `AntigravityProvider` (and `effort`, `installCommand`, `locateAgy()`, `warmUp(model:)`) with `Antigravity.swift`, its checks and fixtures, `SyncrCompanionReplay --route antigravity` and `--freehand-trial`. A host must stop offering the route and treat a saved `"antigravity"` provider as the default (the package never reads a saved route; the Mac's `CompanionSettingsModel` does).

## One child-process module (cleanup-v3)

Removed: `CodexProvider.command(_:_:timeout:)` (it is `ChildProcess.output(of:_:timeout:)`, `package`). Nothing else public changes; every route spawns through `ChildProcess` with the limits, kill and environment it had.

## One effort table (cleanup-v3)

Internal only: pi's, pi-ai's and the Codex CLI's effort rules moved into `Effort.swift` beside the key routes'. The strings sent are unchanged and `SYNCR_CODEX_THINKING` is kept.

## Check-only surface narrowed (cleanup-v3)

`CodexProvider.newestSol`, `OpenAIProvider.streamingBody` and `ClaudeProvider.streamingBody` are `package` (only checks and Replay call them; the Mac does not). Removed: the `SYNCR_LIVE_ASK` check, `SyncrJudge --smoke`, the codemode drawing trial in `companion-helper` and its `@earendil-works/pi-codemode` dev dependency.

## One pause rule (cleanup-v3)

Added: `TriggerMachine.pauseDue(now:lastActivity:lastPause:changed:mode:)`, the 3 s quiet and 20 s spacing rule on its own. `ready(at:)` calls it, and the Mac's read-along tick calls it instead of repeating the numbers.

## Companion bugs, Mac half (improve-v2)

Added: `CompanionEngine.setMeter(_:)`, the budget a new engine starts from once the engine before it has saved what it spent. `PassageFinder.find(_:in:near:)` and `ResponsePlan.additions(…, selection:)`: a quote that stands twice resolves to the copy inside the passage asked about, else the nearest, else the first (with no passage, the first as before).

Changed: the handwriting-only prompt (`inkInstructions`) now offers `reply` on a thread the request names, and a reply there is parsed as on a typed note.

## Your own agent as the companion (improve-v2)

Added: `AgentLink` (`attach(connection:name:)`, `detach(connection:)`, `close()`, `wait(connection:seconds:goesOn:)`, `answer(connection:id:text:)`, `expect(_:)`, `isAwaited`, `linkedName`, `changed`), `AgentRequest`, `AgentWait`, and `LinkedAgentProvider(link:)`, a `CompanionProvider` whose one model is "agent". `CompanionProvider.inkDeadlines` (default nil): the deadlines a route needs for a sketch; the engine starts from them, and `setInkDeadlines` still replaces them. `StreamRequest.check`: what the engine will make of a whole answer, for a provider that can ask again.

## Who answers where (agent-notes v1, 2026-12-26)

- `AgentLink` holds agents by reach, a note or nil for every note. `attach(connection:name:note:once:)`, `wait(connection:note:seconds:goesOn:)`, `expect(_:note:)` take the note; the old calls mean every note. Added: `isAwaited(note:)`, `linkedName(note:)`, `leave(connection:note:)`, `release(connection:note:)`, `AgentWait.moved`.
- `LinkedAgentProvider(link:note:)`.
- `AgentLink.noAgent` now says "to this note".
- `AgentLink.answer(connection:id:text:over:)`: `over` (default nothing) is called unless the reply asks for the answer again.

## Hardening (hardening-v1, 2026-12-27)

- Added `CodexProvider.locateCodex()`, now the default `executable` of `CodexCLIProvider`: `codex` is looked for as `pi` is.
- `Reader.save` refuses a set too large to load again, and renames a file it cannot read before writing over it.
- `LocalDecisionLog` renames its file `companion-decisions.1.jsonl` at 1 MiB, keeping one earlier file.
