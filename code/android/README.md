# Syncr Android

Offline-first handwriting and typed notes for the phone (S Pen first), plus **Tablet mode**: **Pen** writes into the Mac's note;
**Trackpad** controls the Mac cursor with fingers. Both use the paired Wi-Fi Mac link; live ink can also go by
Bluetooth LE as an extra path, or the only one (Settings > Mac link, "Connect by"). Kotlin + Compose, AndroidX Ink 1.0.0 for
rendering, and the Rust core (`../core`) for all storage, history and validation through generated
UniFFI/JNA bindings (`../core/generated/kotlin`, `../core/generated/jniLibs`, arm64-v8a only).

App ID `dev.syncr.prototype`, minSdk 26, target/compile SDK 36, JVM 17.

## Themes

Two sets of colours, and every colour the app draws comes from one of them. The **theme** (`ui/theme/ThemeStore.kt`, blended by the
core's `theme_palette`) colours what surrounds a note; the **paper** (`PaperColours`, generated from `../shared/paper.json`) is the
page and everything drawn straight on it, dark or light. The exceptions are pen ink, shadows and the Tablet pad's black ground.
Settings is one page (`ui/SettingsSheet.kt`), with Find. Under Appearance: Colour mode, a dark and a light theme (each row opens
its page, with Add for one of your own from Syncr's and the editor for it: one file each in `filesDir/themes/`, copied and
pasted as text; `ui/ThemePreview.kt` draws the theme being edited, and a tap on a part finds its colour), Paper: Automatic (the
paired Mac's, else the theme's), Light or Dark, and Home shows: Cards or List.

A worded button is known by its edge (`ui/PenEdge.kt`): dots, or the pen's line for the one you probably want, red when it
takes something away. `TextAction`, `PrimaryAction` and `Chip` draw it.

## Commands

From the repo root (the `syncr` script picks the device; set `ANDROID_SERIAL` when more than one
phone, transport or emulator is connected):

```sh
./syncr devices                              # list ADB devices
./syncr emulator                             # start the Medium_Phone_API_37.0 AVD
./syncr app_update                           # build, install and open
ANDROID_SERIAL=emulator-5554 ./syncr app_update
ANDROID_SERIAL=R5CW12345 ./syncr app_update
./syncr logcat                               # SyncrLink + crashes
./syncr pair PHONE_IP:PAIRING_PORT && ./syncr connect PHONE_IP:DEBUG_PORT   # wireless debugging
```

From `code/android/`:

```sh
export JAVA_HOME=/opt/homebrew/opt/openjdk@21
./gradlew :app:testDebugUnitTest :app:assembleDebug :app:assembleDebugAndroidTest
./gradlew :app:testDebugUnitTest -PsyncrNativeHost=true   # adds HostCoreIntegrationTest and the *HostTest classes (real core, LoopbackHostTest included) against the Rust host lib
python3 scripts/verify-apk.py                            # APK packs the current core .so, JNA, Ink; uncompressed arm64
./gradlew :app:lintDebug
./gradlew :app:connectedDebugAndroidTest                 # device/emulator only; installs the app
```

Re-run `verify-apk.py` (after `assembleDebug`) whenever the core's `.so` is rebuilt.

## How to measure writing latency

The pen path has `android.os.Trace` slices (no-ops unless a trace is recording, only for a debuggable
build): `syncr.input.touch` (whole touch handling), `syncr.wet.start`, `syncr.wet.add` (Ink add plus
the prediction call), `syncr.wet.finish`, `syncr.wet.handoff` (wet to dry in one frame) and
`syncr.dry.draw` (all dry strokes in a frame). Use a debug build, install it yourself, then write
on the canvas while recording (S23, USB or wireless adb):

```sh
adb shell perfetto -o /data/misc/perfetto-traces/syncr.pftrace -t 15s \
  -a dev.syncr.prototype sched freq view gfx input binder_driver am wm
adb pull /data/misc/perfetto-traces/syncr.pftrace && open https://ui.perfetto.dev   # drop the file in
```

On the phone instead: Developer options, System Tracing, record a trace with the app selected.

What to look for in the Perfetto UI:

- `syncr.input.touch` on the main thread should stay well under 1 ms per event; `syncr.wet.add`
  is most of it.
- `syncr.dry.draw` should not appear while only the pen moves with ink; it appears at pen-down, pen-up,
  finger pan/zoom, eraser, lasso and selection. If it shows during plain writing, a dry invalidate
  regressed. The screen's chrome (the title band, the folding tool bar) must not add any either:
  `NoteCanvasView.update` does nothing for a state, theme and masthead it has already drawn (`CanvasInputs`).
- Around pen-up, `syncr.wet.handoff` followed by one frame that draws the stroke: no gap frame and no
  second copy.
- Frame timelines (`gfx`, `view`): long `Choreographer#doFrame` slices while writing mean the dry layer
  is working when it shouldn't.
- Prediction and smoothing feel can only be judged on the device; compare against Samsung Notes
  side by side at Raw and Default smoothing.

## Map

| Path | What |
| --- | --- |
| `MainActivity.kt` | Compose host: which theme shows and whether the page is dark. |
| `ui/` | Compose screens: library, note screen and chrome, settings, dialogs, `NotesViewModel`. `EditorShell.kt` is what the note and canvas editors share. Emulator-only debug hooks are in `src/debug`, with no-ops of the same names in `src/release`. |
| `notes/NotesRepository.kt` | The only door to the core. Public API used by `ui/`. One per app (`NotesRepository.get`), shared by the notes screen and the Mac link. |
| `notes/CoreSession.kt` | Published state, core handles, the one serialized IO worker. |
| `notes/OpenNoteEditor.kt` | Stages strokes, Marks commands, metadata and history; snapshot refresh. |
| `notes/DraftQueue.kt` | Submit/lookup/retry of retained commands; recovery export. |
| `notes/LibraryOperations.kt` | Library tasks on closed notes, card thumbnails. |
| `notes/NotesState.kt` | `NotesState`, `PendingEdit`, `MarkEdit`, `LibraryTask`, `RecoveryData`. |
| `notes/CoreAdapter.kt` | Blocking adapter interfaces over the generated bindings; error diagnostics. |
| `notes/NoteCanvasView.kt`, `CanvasBindings.kt` | The canvas View: routes input, draws the pen's wet ink, lasso and selection. Public API used by `ui/`, which sets it with `CanvasProps` and hears it through `CanvasCallbacks`. |
| `notes/InkPage.kt` | Handwriting keeps the words it was written by (core `inkHome`, `layoutInk`): it moves with them and makes room under its paragraph. |
| `notes/Fan.kt`, `ui/FanOverlay.kt` | The fan: options on an arc round a point (a note's long-press, the S Pen's button). `Fan` is the pure geometry (slots, turning to stay on screen, aim by direction); `FanOverlay` draws the discs; `fanHold` is the 150 ms hold and slide on a note, `FanPopup` its window. |
| `notes/ScrollBar.kt` | A note's scrollbar: its pure geometry (`scrollThumb`) and wake rules (`ScrollWake`), and the child view that draws and fades it without redrawing the ink. Canvases have none. |
| `notes/CanvasTyping.kt`, `CanvasStylus.kt` | The view's collaborators: typing on the page, and the S Pen's button, fan and hover pointer. |
| `notes/Sketch.kt`, `SketchLayer.kt` | The companion's sketches (companion ink): the drawing language's lines into staged strokes as they arrive, the playback by one to three pens (when each stroke starts is the core's `sketchStarts`), the commands that keep, remove and replay one, and what draws the pens and captions. A sketch is staged in `NotesRepository.drawSketch` and stored as a compact parametric `CompanionBody.Sketch` record (zero raw strokes in `s.strokes`) only after the pen has played it. The pen's clock stops while the owner's pen is busy. While Syncr works on an ask, `notes/WaitView.kt` (a small view of its own over the page) shows the core's words and waiting pen where the answer will stand, with Stop under it until the last word or stroke; a stop leaves "Stopped" and Ask again until the owner writes on. A new ask sends the lines of the sketch above the passage (core `earlierSketch`). The hands are the core's `sketchPens`, and each stage's caption shows when the pen begins it. Sketches stored by older builds (`CompanionBody.OldSketch`) are never shown. `CanvasScene` synthesizes each stored sketch once per head via Core `synthesizeSketch` and draws it at its paragraph's live `sketchPlaces` (or pinned canvas coords for handwriting marks). A pinned drawing, free on the page or marks on handwriting, has only × under it: it does not fold and has no words to reply about. The owner's erase, delete, move, resize, turn and recolour are written into the record (Core `editSketch`), one command each, so the sketch stays one item that follows its text and keeps its room; Copy and Duplicate take its strokes as ink. Card thumbnails do not render parametric sketches. |
| `notes/CardControl.kt`, `AnswerRows.kt`, `HeldAnswer.kt` | An answer on the page: its words, its drawing under them when the two hang from one anchor, and a row of worded buttons (Reply, Fold, ×; Only when I ask for what Syncr began by itself) that stands under a new answer until the owner writes on and comes back on a tap. The row's room stays when it is not shown. Buttons are finger only, so the pen writes over them, each is a TalkBack button, and × is always the owner's change, so Undo brings the answer back. One hold opens Copy, Replay and the pages cited. Drawn title: a tap renames. By the Mac's rule, from stored data only: an ask's answer sits under its passage unless Pinned or a Challenge; any other margin note stays in the margin with its replies as one card. Fold is stored in the note (core `stand_command`), so it holds on both devices. What Syncr began by itself (`began` on the anchor) stands under its passage and says why. The typing bar's Undo and Redo take the newest thing, typed or done to an answer (`AnswerHistory`). |
| `notes/Passage.kt`, `ui/CompanionPill.kt` | A passage chosen on the page and the pill beside it (Ask and Draw). The answer streams onto the page (`NotesRepository.askInPlace`), stored only when whole; another ask while words or a drawing are still coming is refused, not allowed to drop them; nothing of it is laid out while the pen is down. The ask sheet (typing bar, `/ask`, Reply) is the passage and one line that Return sends; without a ChatGPT sign-in the sheet and the banner offer Open Settings, at the sign-in, over the note; an ask's first line may name a drawing (`PhoneCompanion.decided`), drawn beside the words and stored with them, the pen starting after the last word. |
| AI Lasso | The AI Lasso is the lasso with `ToolState.ai` set (bar and fan; the Tablet pad has none): its loop chooses the words inside it (`lassoPassage`) instead of selecting. It opens the pill. The ordinary lasso's menu (`ui/SelectionUi.kt`) has Ask and Draw too while the selection holds free text or the owner's handwriting (`selectionTarget`); a selection of one drawing under words has Ask alone, which opens its Reply. |
| `notes/Handwriting.kt`, `CropPicture.kt` | Marks on handwriting: the AI Lasso copies the strokes, and the core's clusters and a tagged picture (always the light page) are made off the main thread as the AI Lasso's pill opens, or at the tap in a selection's menu. Ask or Draw sends it to the model (`PhoneCompanion.sketchInput`; the one in Settings > Model, which also answers); the marks are stored hung from that place on the canvas, only if the clustered strokes have not changed. Sketch strokes are never taken for the owner's writing. |
| `notes/CanvasInputs.kt` | What `NoteCanvasView.update` last rebuilt from, so a recomposition with nothing new does no work. Anything else `update` comes to depend on goes in it, or calls `forget`. |
| `notes/NoteRenderer.kt` | Draws a note's open-page paper, text (margin notes) and dry ink for a `NoteFrame` (mapping, size, layout), with no input, editing state or View; the editing view's pen, selection and field state reach it through `NoteOverlay`. |
| `notes/NoteTitle.kt` | The title band's words (the note's title or date, its notebook and when it was edited), shared by the notes screen and the pad. |
| `notes/NoteCopy.kt` | The phone's read-only copy of a note as the pad draws it (`NotesRepository.peek`); never the editor's state. |
| `tablet/PadNote.kt` | The pad's note: `PadNoteLayer` draws a rectangle of the copy with `NoteRenderer`; `PadNoteFeed` keeps the copy of the Mac's target note current as sync changes it. |
| `notes/CanvasScene.kt` | What to draw: snapshot + staged edits + local handoffs; hit-testing. |
| `notes/CanvasViewport.kt` | Viewport state, pan/zoom/fit/fling; `PanZoomTracker`. |
| `notes/PenCapture.kt` | Pen gesture capture, tool choice, palm rule. |
| `notes/PenSampler.kt` | Reads the pen out of a touch event for both the note and the Tablet pad: each axis once per sample (history oldest first, then current), the device's tilt/orientation once per gesture, and the one cancel rule. View pixels only; each consumer maps them. Host-tested through `PenInput` (`PenSamplesTest`). |
| `notes/CanvasSelection.kt` | Lasso/long-press selection and move/resize. |
| `notes/DryInkLayer.kt` / `WetInkBridge.kt` | Dry-ink cache and renderer / front-buffer wet ink. |
| `notes/StylusHoverIcon.kt` | Brush-sized system hover pointer for the stylus. |
| `notes/PageLayout.kt`, `SheetGeometry.kt`, `Selection.kt` | Pure canvas geometry, measured samples (`MeasuredGesture`: primitive arrays, one per view reused across strokes, boxed only when the stroke is handed out), affine math. |
| `notes/NoteGeometry.kt` | `NoteGeometry`: where the paper is. `OpenPageGeometry` (the open page: one column with no bottom), `CanvasGeometry` (no edges). The viewport, wet-ink clips, paper drawing and cards ask it; nothing else reads 4800 or the lowest ink. The one-page column has no sides: with Settings > Ink > Ink in margins on (the default) pan and pen go past its edges; off, new ink is held to 0..4800 and the view reaches only that and ink already beyond. The Tablet pad is never bounded by it: the Mac's setting sets the pen frame. |
| `notes/OpenPage.kt` | `Xn` and `LegacyPage` read the core's `page_rules()`; `OpenPage.hasFixedPages` recognises a note whose pages are not one auto-height sheet, which the app refuses to open (below). |
| `notes/NoteViewStore.kt` | Per-note Read mode kept on this device. |
| `notes/InkBrushes.kt`, `InkPreferences.kt` | Brush styles and Ink families; local rendering prefs. |
| `notes/Thumbnails.kt`, `RecoveryExport.kt`, `Notebooks.kt`, `FingerTaps.kt` | Cards, recovery JSON, notebook names/filters, tap classifier. |
| `editor/` | Typing rules, the slash menu, `[[` completion and one editing session's undo, as plain Kotlin. |
| `canvas/` | Infinite canvases: viewport, grid index, minimap, saved views, per-device canvas settings. |
| `companion/` | The phone's companion: what it asks, how it reads the answer, and the ChatGPT-plan sign-in and requests. Every request to a model is counted before it is made in the day's meter (`Meter.kt`, the Mac's numbers; *Daily limit* and *Unlimited* in Settings); an ask past the limit asks first. |
| `companion/PauseRule.kt`, `ReadAlong.kt`, `ui/Answers.kt` | *When I pause*, chosen under a note's title ("Syncr answers": When I ask, When I pause, or Off, which stays shown so it can be left). Only keys and this phone's pen count. `PauseRule` (the Mac's, held to the same cases in `code/shared/companion/pause-v1.json`) says when; the cheapest model looks first, and only if it says so is the answer asked for, in words, and stored as the companion's with why. Nothing is read with the app behind, offline, past Syncr's half of the day, or in Tablet mode. |
| `files/` | Sharing, saving a copy of, and importing or opening document files. |
| `stipple/` | The soft front and the sonar grid (pure maths), page-change effects, feathered lines, and the ordered-dither stipple that only loading paper and grain edges still use. |
| `PointerActivity.kt`, `tablet/` | Portrait/landscape Pen and finger Trackpad modes; see [POINTER.md](POINTER.md). |
| `link/` | The Mac link, plain JVM (no Android imports): wire framing and control messages, session state machine, sync sender, send scheduler, pen ring and frame pump, reconnect. The link's development instruments (`LinkTaps`, `PenTrace`, `TextTrace`, the hitch recorder) are in `src/debug`; `src/release` holds no-ops of the same names. |
| `link/android/` | The Android shell of the link: `LinkController` (lifecycle, Wi-Fi lock, notes bridge), `NsdFinder`, `PrefsPairingStore`. UI: `ui/MacLink.kt`. |

## Mac link

Phone and Mac over the local network. Both speak version 1 of the link, with two-way note sync, and must be the current build. The codec and limits are in the core (`wire.rs`), with shared vectors in `../shared/link-v0/` and `link-v1/`.
**Plain TCP, no encryption** (owner decision of 2026-11-14): the pairing token and the notes are readable by anyone who
can capture the Wi-Fi traffic. Off by default. Settings, "Mac link", switches it on.

- **Lifecycle.** Connected only while the link is on and an activity is started (the notes and the Tablet pad count together, so going
  between them keeps the session; after the last screen stops there is a 3 s grace). `NsdManager` finds `_syncr._tcp`; a typed `host:port` is the fallback. Pairing is the four digits the
  Mac shows (five tries); the token and the Mac's ID are kept in the app-private `syncr-link` preferences. Forget deletes them. The Mac's
  "Pair a Phone" QR code is a `syncr://pair` link that opens the app with the Mac's address and ID (`link/PairLink.kt`).
  Any app or web page can fire such a link, so the screen shows the address and nothing is sent until **Connect** is tapped, also
  for the paired Mac. While
  connected the app holds a `WIFI_MODE_FULL_LOW_LATENCY` Wi-Fi lock. After a drop it retries at once, then after 0.5, 1, 2, 4, 8 and
  every 10 seconds, with jitter (`link/Backoff.kt`).
- **Notes.** Sync is two-way and the Mac holds the primary copy. The core's `SyncPlan` decides what is announced, asked for, pushed and
  retried (`link/SyncEngine.kt` carries it out). The phone sends either a whole copy (`export_copy`) or, when smaller, just the
  operations the Mac lacks; it makes the file on the notes worker (never the pen thread), hashes it (SHA-256), sends it in 16 KiB
  chunks, one transfer at a time, and deletes the temp file (`cache/link-out`). A file from the Mac is verified and applied to the
  phone's library, waiting for the editor.
- **What the app wants.** The open note, the pad and its mode, the pen frame the Mac last reported, the tool and the trackpad are one
  store, `link/LinkWishes.kt`, that `LinkController` keeps for the app's life and hands to every client. Each connection's session tells
  the Mac all of it at welcome, in one order (`viewing`, `pad`, `padmode`, `tool`, `frame`; `pointermode` once the Mac says it takes
  pointer input), and only what changed after; the frame is only ever asked for again, never echoed. A trackpad whose queue fell behind
  stays off, across reconnects, until the app asks again. `WishReplayTest` pins every combination (`src/test/resources/link/wish-replay.txt`).
- **Live mirror.** While you write in a note, one preview frame per input batch goes out in canvas units with the stroke's real ID (the ID
  the stroke is then saved under), so the Mac's copy neither blinks nor doubles. Real samples only, never predicted points. Preview only:
  the next synced copy is the durable result.
- **Tablet mode.** Pen writes live frames and durable stroke commits into the Mac's writable note. The link has one coordinate space, the note's
  canvas units, and the pad stands for one rectangle of it in that rectangle's own shape: Local the pen frame (it fills the pad),
  Whole view what the Mac's window shows (centred, never squashed). Until the Mac has said what that is, the pen writes nothing. Trackpad instead sends relative cursor, click, drag and finger-scroll controls through an independently
  versioned pointer extension, and the S Pen works the Mac's cursor as a drawing tablet over one Mac screen (`TrackpadPen`). It requires Mac approval and Accessibility permission, works without a note/S Pen, and never creates a note.
  Both modes offer persisted Landscape / Portrait / Auto orientation; Trackpad draws local fading finger trails. Trackpad has themed sliders for pointer/scroll
  speed and, under More, acceleration, defaulting to 3× pointer speed and 4× scrolling before the adjustable fast-swipe boost. See [POINTER.md](POINTER.md) for controls, safety limits and pending verification.
- **Where the pen touches the link** (and why it costs the local ink nothing). `NoteCanvasView` calls `InkMirror` (a `link.PenFeed` ring)
  only after the wet ink has been given the sample: `begin` after `wet.start`, `sample` after `pen.addInkSample` (the same values, read once
  by `PenSampler`), `flush` after
  `wet.add`, `end` after `wet.finish`. The ring is a fixed array of preallocated slots written by the UI thread and published with one
  volatile store plus an `unpark`; no lock, no allocation, no core, disk or socket call (stroke IDs come from a pool filled on the link
  thread; `newId` is a core call). A full ring drops preview batches (the receiver sees an index gap and drops that preview cleanly) and
  keeps room to end a stroke; a stroke that will be committed keeps its samples in a `Spill`, the one path that allocates. Frames are
  encoded by the core's `InkOut` on the link thread, and stream messages are written to the socket by their own thread
  (`link/StreamWriter.kt`). A dead or slow Mac fills the ring and nothing else. A stroke only exists on the link when the link is up at pen-down.
  The link thread never waits on that writer (improve-v1 P3): it asks for room in the message's lane before it takes the message from
  where it waits (the control queue, the core's queue, the file), so a held or slow stream never stops the datagrams and Bluetooth getting
  new frames, and a frame the core has numbered (the Mac matches the stream's count against the datagram and Bluetooth numbers) is
  always written. Lanes: preview frames 1,200 / 512 KiB, stroke chunks 512 KiB, control messages 256 / 64 KiB, and a file chunk or
  trackpad packet only with nothing ahead of it. **Worst case the writer holds about 1.1 MiB** (plus one message over its bound per
  lane). With the preview lane full (about 2.5 s of a stream that does not move) the core's own queue merges and drops frames that have
  no number yet, and the datagrams stop too: they cannot run further ahead of frames the stream must still carry.
- **Latency.** Pen event time to socket write and ping round trip, as p50/p95/max under `SyncrLink` at stroke/session end, labelled with what
  they exclude (digitiser, display scan-out, Mac decode/present). The same line includes `wifi-lock-held`, requested lock mode, Wi-Fi link speed,
  frequency/band, RSSI and battery-saver state (a snapshot at report time, not per latency sample). Unreadable/redacted fields say `unavailable`.
  `low-latency-effect=unobservable` is deliberate: the public API reports lock ownership, not whether firmware actually entered low-latency mode.
  Existing ACCESS_WIFI_STATE suffices for these non-location radio metrics where Android exposes them; no new permissions are requested. SSID,
  BSSID and scan/location fields are not read: those can require location permission. This gathers evidence for the next slow-network report,
  not a claimed latency fix. The same line has pen event to pump (the link thread taking the batch from the ring, where a frame's `sent_ms` starts). The Mac reports
  `phone-pump-to-mac-presented`, from that pump time to its drawable presented: the two together are the pen's whole path, less the digitiser
  and scan-out. Pen-to-write is approximate under preview merging/drops.
- **Diagnostics.** Info-level `SyncrLink` lines name state changes, actual pad controls written, every target (IDs shortened to eight characters),
  and each Stream stroke's begin, end/sample count or cancel, and commit queued. Rejected pen-downs include the reason even when the link is off.
  Rejection reasons pass through a bounded ring to a worker; successful-stroke logging is on the link worker. No logcat call is on the pen path.
  See [POINTER.md](POINTER.md) for exact working-stroke lines. Pairing tokens are never logged.

**Permissions.** `INTERNET` (TCP and NSD), `ACCESS_WIFI_STATE` (precaution for NSD; not known to be required), `ACCESS_NETWORK_STATE`
(to reconnect when Wi-Fi comes back) and `WAKE_LOCK` (the Wi-Fi lock) are normal permissions with no prompt. Bluetooth ink adds
`BLUETOOTH` and `BLUETOOTH_ADMIN` (up to Android 11), `BLUETOOTH_SCAN` (`neverForLocation`) and `BLUETOOTH_CONNECT`; turning on
a way with Bluetooth in "Connect by", or the first time Tablet mode opens, asks for "Nearby devices", and Bluetooth ink needs Android 13. Not added: `CHANGE_WIFI_MULTICAST_STATE`
(`NsdManager` does not need a `MulticastLock`). Newer Android releases are adding a runtime "local network" permission; this app
targets 36 and does not request it.

### Host probe

The phone side of the link as a host JVM process, for testing against the real Mac app with no phone (`src/linkProbe/.../link/Probe.kt`).
`src/linkProbe` holds the host runners (the probe, the joined test, the fault table) and what they share with the link tests:
`PhoneDriver` (one real client and what its events said), `awaitLog`, `Report`, `playPen`, and `FaultTransport`, the phone's path
that can be switched off, held, cut or throttled. The unit test compilation builds that folder too; `src/test` holds the tests and
their fakes (`FakeMac` is the one Mac the link tests talk to, with that path as `mac.path`).
A link test that waits for the link's own time (retries, the watch, the status hold) runs the client on `FakeClock` and moves it with
`advance`; only the latency measurements (`CarrierIndependenceTest`, `InputBehindBulkTest`) time real waits.
It makes a temp library of two notes (or copies `--library`), pairs, sends the manifest, serves `want`ed notes with the real `export_copy`, plays one
mirrored stroke and one Stream stroke at 240 Hz in real time, then waits for pings. Needs the host core (`code/core/generated/host`).

```sh
export JAVA_HOME=/opt/homebrew/opt/openjdk@21
./gradlew -q --console=plain :app:linkProbe --args="127.0.0.1:PORT --code 1234"      # code omitted: asks on stdin
#   other options: --library DIR  --store FILE (keep the pairing; a second run needs no code)  --timeout SECONDS  --no-mirror  --no-stream
```

It prints one line per result, all starting `PROBE`: `library`, `status phase=…`, `welcome mac=… epoch=…`, `sync want ids=…`,
`sync have id=… seq=…`, `sync wanted=N delivered=N`, `mirror stroke=… note=… sheet=… samples=240 frames=N`,
`target note=… sheet=… writable=…`, `stream note=… sheet=… samples=240 frames=N commit=queued`,
`latency pen-to-socket-write … | round-trip … | excludes …`, `log …`, and last `PROBE done ok` (exit 0) or `PROBE FAIL <step>: <why>`
(exit 1). The same script runs against a Kotlin fake Mac in `LoopbackHostTest`.

`--join` runs the joined test instead (`JoinTest.kt`, driven by `code/shared/link-v0/join-test.sh`, which starts the Mac app, passes `--mac-log`, `--mac-control` and `--mac-library`, and checks both logs): it prints `JOIN PASS/FAIL <step>` lines and exits non-zero on any failure.

**Link off by default.** `LinkPolicy.ENABLED_BY_DEFAULT` is false; `LinkController` creates the client (sockets), the discovery object and the Wi-Fi lock only when the link is switched on in Settings and an activity is started (`LinkPolicy.shouldRun`), and holds the lock only while connected (`LinkPolicy.wantsWifiLock`). Tested on the host in `MacLinkTextTest`; the Android-side wiring itself is read, not run.

## Notes are open pages

Every note is one open page: one auto-height sheet with no box, no fixed size, and margins that take ink. New note makes it at
once (no size screen), as do imports and every other path that makes a note. Syncr has no page thumbnails, flip, Add page, Page
size, page templates or paper colours. Canvases are separate and unchanged.

The fit (the opening view and a double tap) shows whole lines (`OpenPageGeometry.fitScale`): the 1600-unit phone
column, or the text column when the Mac set it wider, unless its letters would then be too small to read (under two thirds of their
size in the phone column).

A note does not scroll sideways, as Obsidian's does not (quiet chrome L15, the Mac's L14): it is as wide as the phone column, the text
block or the ink already beyond them, whichever reaches further. At the fit the view does not move sideways; zoomed in it pans within
that width; zoomed out, or on a landscape screen wider than it, it stays centred
(`OpenPageGeometry.sideways`).

A note that already has fixed pages (any fixed size, or more than one page) is not opened: opening it, from the library, a link or
an import, shows "This note has fixed pages, which Syncr no longer has." with a Close button (`NotesRepository.open`,
`NotesState.refused`). Nothing is changed or deleted. The core still reads pages, which is how these notes are recognised.

## Rules

**Threading.** Every core call that touches storage, the codec or a handle (and close) runs inside `CoreSession.work`/`background`:
one IO dispatcher behind one mutex; none runs on the UI thread. The UI thread calls only the core's pure rules (the page numbers), and takes new IDs from `ReadyIds`, a pool filled off it. Staging edits only
appends to state; delivery happens on the worker.

**Text.** The phone draws and edits text blocks (`notes/TextCommands.kt`, `notes/CanvasTextInput.kt`). Stroke commands and core
`export_copy` preserve text blocks and their history. The note's undo/redo is disabled when its exact dependency set touches a text head
(including a mixed text/ink batch; `handwritingHistoryAvailable` in `notes/OpenNoteEditor.kt`); an editing session has its own history (`editor/EditHistory.kt`).
The recovery export writes text mutations as well as stroke ones.

**Durability.**
- A drawn stroke is not saved. Status says *Saving* until a core receipt is represented in a
  snapshot; only then does its overlay go.
- Commands and IDs are allocated once and retried or exported unchanged; a lost reply is resolved by
  `lookup`, never by a second submit. History captures target and dependencies from one snapshot.
- One eraser, selection or recolour gesture is one atomic Marks command (max 1,024 strokes).
- Leaving a note with unsaved work needs Retry, an exported recovery file, or a confirmed Discard (only the last two once nothing but set-aside edits is left). An edit the core refuses for good is taken out of the queue with the edits that name it, so later writing still saves; what it held waits in `NotesState.setAside` for the recovery export (a refused Undo or Redo is dropped).
  `closeNote` must succeed before the handle is released; on failure nothing is dropped.
- Library tasks (move/rename/archive/delete) run only with no note open, and are
  retained until they complete.
- **Delete** is for good, after one question whose safe answer is Keep it. The delete reaches the Mac over the link, and the Mac's deletes are applied here; a copy with newer writing is kept, and its card says so until it is opened or put away.
- Limits: 100,000 samples per stroke, 64 drafts / 500,000 queued samples. Hitting one cancels the
  whole gesture; it is never truncated.

**Input.**
- Fingers never ink: they pan, pinch, tap (2 = undo, 3 = redo, double = fit, if enabled) and
  long-press to select. The pen draws, erases or lassos.
- Each stroke freezes the canvas mapping at pen-down. New ink goes to the note's one sheet
  (a canvas has one sheet too).
- Palm rule: a finger landing within `palmMs` (setting, default 300 ms) of pen-up is ignored until
  it lifts. Pen contact abandons any finger gesture.
- The eraser end, or the side button held while Settings' "Pen button" is "Erases", erases whole strokes. By default the button shows the tools.
- Pause, cancel, lost contact or a second pen cancels the gesture without saving.
- Wet ink is Ink's `InProgressStrokesView` (pen only, front buffer). A finished stroke stays on
  the wet layer until Ink hands it over, then becomes dry ink in the same frame.

## Unverified on hardware

The instrumented tests (`app/src/androidTest`) compile but have not run on a device. Not yet
checked on a real phone: S Pen pressure/tilt/orientation and the eraser end, palm rejection feel,
wet/dry visual handoff and latency, the stylus hover icon (Android 14+; One UI may ignore it),
rotation and Activity recreation, process death after a receipt, SAF recovery export with real
providers, storage-full UI, JNA loading on device, and large-note performance. Tablet mode
hardware checks are listed in [POINTER.md](POINTER.md).

Host tests and joined loopback do not establish hardware latency or Wi-Fi behaviour.
