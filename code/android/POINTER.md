# Tablet mode: Pen and Trackpad

Both modes use the existing **Mac link** pairing, over Wi-Fi or by **Bluetooth only** (below). Bluetooth/HID is not used. The TCP link is **not encrypted**; use Trackpad only on trusted Wi-Fi. Pairing is not protection against an on-path attacker who can capture its token. `PointerActivity.kt` retains its old name for existing entry points.

## Open and configure

1. Enable Mac link and pair the phone with Syncr on the Mac (phone Settings → Mac link, four-digit code).
2. Open Tablet mode. The pad fills the whole screen, edge to edge; a floating column on the right shows the current tool and two buttons switch **Trackpad** and open the **Tablet mode** sheet (the link's state, Pen or Trackpad, their controls, how to hold the phone, Leave). Tools are chosen on the Mac's tool bar, and the Draw | Type switch at the top right of the Mac's window says whether the pen writes or places the text cursor.
3. **Hold the phone** offers **Sideways**, **Upright**, or **Auto**; **The pad shows** offers **Part of the page** (Local below) or **Whole window** (Whole view below). Mode, orientation, finger trail and that choice persist locally.

The pad is black and immersive. Rotation cancels active gestures before remapping; no ongoing stroke or drag is stretched into a new orientation. Pen's Local frame now accepts portrait aspect ratios down to 0.25. Whole view is centred in the pad in the shape of the Mac window's view, so the note is never squashed.

## Bluetooth only

Settings → Mac link → **Connect by** (or **Use Bluetooth** on the pad when the Mac is not found): the same link with no network, for a phone already paired over Wi-Fi. Needs Android 13 and "Nearby devices".

- **One way.** Strokes, the Eraser, Undo and the pointer go to the Mac; no copy of a note goes either way. A stroke is saved in the Mac's note by the same commit and answer as over Wi-Fi, and waits in the outbox while the radio is gone. Back on Wi-Fi the note syncs as always.
- **The channel** (`link/android/BleLink.kt`). The Mac advertises one fixed service; a characteristic says which L2CAP channel carries the link, which then runs over it unchanged. Bluetooth LE is not bonded, so the stream is sealed with the pairing (`SealedStream`, vectors in `code/shared/link-v1/sealed-vectors.json`): each end proves it holds the token without sending it, and every record is encrypted under keys made for this connection from the token and a key pair each end makes for it, so a token overheard on Wi-Fi does not open what Bluetooth carried. A Mac that cannot is passed over.
- **Live ink** goes only by the Bluetooth carrier's writes, never on the stream, which shares the radio. Each write is sealed on its own with a count (`InkSeal`), because one may be lost, and an empty one says the phone is there; the same holds beside Wi-Fi; a frame that is lost is made good by the stroke's commit. Trackpad packets keep 11 ms apart, one a connection interval, and what waits is merged.
- **What the pad shows.** The phone's copy does not change meanwhile, so the pad keeps drawing its own strokes (`PadInkHandover`, 4,000 at most, for the app's run) and leaves out what the Mac says is no longer where the pad has it (`strokes_gone`: undone, erased or moved). For that the phone says how far its own copy of the shown note goes (`want`, with the newest operation of each author, `SyncEngine.tellHeads`), and no copy answers it: a stroke changed on the Mac while the two were apart counts too. A note this phone has no copy of shows only what is written on it here, and says so.

## Pen

S Pen input writes into the note open in Syncr on the Mac, saved there rather than on the phone. A note is created when Pen opens if no writable destination is available under the existing pad rules.

- **One coordinate space.** Everything the pen sends (ink, hover, the Eraser, Lasso and Typing paths) is in the note's canvas units, through one rectangle the pad stands for: the pen frame in Local, the Mac's view in Whole view. The pad's active area takes that rectangle's own shape, one scale. There is no view-relative ink, no target revision and no Read mode (`scroll`). Until the Mac has said what the rectangle is, the pen writes nothing.
- **Local:** the rectangle is the pen frame on the Mac's open page, with the pad's shape, so it fills the pad. Two fingers move the frame; pinch resizes it. Only the paper limits it, on both ends; the Mac's answer is the frame that counts.
- **Whole view:** the rectangle is what the Mac's window shows, centred in the pad. The wet stroke is drawn as in Local.
- **The pad draws the note itself** (native pad v1 N.2, `tablet/PadNote.kt`): the phone's own synced copy of the Mac's note, through the notes screen's renderer, in the phone's theme. Local: the pen frame's rectangle. The Mac sends no picture of the note any more (N.5 removed the `0x53` message, the picture's decoding and drawing, and the thumbnail). With no copy yet the pad shows blank paper (still writable) and, after a second, "catching up" over the connection's line. The pad's own stroke (Local) is drawn wet with the pen it is sent with by the notes screen's wet layer, stays as dry ink in the note after pen-up, and gives way to the copy's stroke in the frame the copy holds it (matched by ID); a stroke the Mac refuses leaves the pad, and one the copy never gets leaves after two minutes of connected time (`tablet/PadInkHandover.kt`). **Text and cards are placed by the Mac's `layout` message** (native pad v1 N.3, `notes/MacLayout.kt`, `Typeset.document(placed = ...)`): each typed line breaks where the Mac broke it and sits at the Mac's top, each card in the Mac's rectangle (an answer card shows the answer only, as the Mac's does), drawn with the phone's own fonts and theme. A text block whose words differ from the ones the Mac laid out (compared by stamp) and anything the message does not mention is laid out by the phone as before; so is the whole note until a layout arrives. The notes screen never uses it. **By Bluetooth only** no sync brings the phone's copy up to date, so there the message also brings the note's title and every typed word (`title`, `LayoutBlock.text`; at most 24 KB, once a second), and the pad shows those in place of its copy's (`MacLayout.page`), also for a note the phone has no copy of. None of it is written into the phone's note. What is not typed is not brought: strokes made on the Mac do not show, and a drawing or an answer the phone does not have leaves its room blank.
- **One selection** (draw-mode v1): the Mac holds it and sends the selected IDs (`selection`, empty: nothing) whenever they change and when the pad opens; the pad boxes them from its own copy, so letting go on the Mac lets go here. A pen that goes down on the box or a handle moves, resizes or turns it through the notes screen's own selection code, ink and box together, with no lasso trail. The pad holds the strokes there until the copy has them elsewhere (the Mac's change synced), for at most ten seconds after pen-up, as with the Eraser. Which strokes a lasso takes is the core's one rule (`ink/lasso.rs`), the same on the phone's notes screen and the Mac.
- The copy only changes when sync applies something: the link owns the notes repository for the app's life (`LinkController.notes`), so it syncs whichever screen is in front.
- Cancel, second pen, resize, focus loss or pause drops an unfinished stroke. Changes to target/sheet/writability cancel a stroke rather than commit against stale coordinates.

## Trackpad

No note or S Pen is required. Finger input controls the **Mac system pointer**, including other apps:

| Gesture | Action |
|---|---|
| One-finger move | Relative cursor movement |
| One-finger tap | Left click |
| Two-finger drag | Vertical / horizontal scroll |
| Two-finger tap | Right click |
| Double tap, keeping the second contact down | Left-button drag once the finger moves or holds (about 150 ms); lift releases |
| Two quick taps | Double click |

The S Pen is a drawing tablet (below). Adding/lifting contacts reanchors the gesture so the cursor does not jump, and the last finger after a two-finger scroll cannot accidentally start moving the cursor. A third finger brushing past pauses a scroll (no click, no cursor motion) and the scroll resumes from where it is once back to two fingers. A scroll starting right after a tap never presses the button: a drag is only a candidate until the finger moves or holds.

### The pen

In Trackpad the S Pen works the Mac's cursor in any app, as a drawing tablet does: hover moves the cursor, touching presses the left button, moving draws, lifting lets go. X and Y only, no pressure.

| Pen | Action |
|---|---|
| Hover | Cursor moves to that place, button up |
| Touch down | Left button down at that place |
| Move while touching | Cursor moves with the button down (a drag, or ink in a drawing app) |
| Lift | Button up at that place |

- **Where.** The pad stands for the whole of one Mac screen, the one the cursor is on (`pointerstate` carries its `aspect`, width over height, and again when the screen or its size changes). One scale, so a circle stays a circle: the active area is the screen's shape, as large as fits, centred. A point outside it is held at its edge. Without an `aspect` the pen does nothing.
- **Packets.** `pointer` carries `ax`, `ay` (0 to 1 across and down that screen, at most 5 decimals; both or neither) with `dx`, `dy` 0, and `buttons` 0 or 1. While touching, the heartbeat repeats the last packet every 150 ms (the Mac ends a silent drag after 1.2 s).
- **Palm.** Fingers are ignored while the pen hovers or touches and for 300 ms after, and a finger gesture in progress ends when the pen arrives (`TrackpadPen.blocks`, `TrackpadView.fingersAway`).
- **Let go.** Cancel, focus loss, pause, a panel opening or the screen changing lets go of the button where the pen was (`TrackpadView.releaseAll`).
- **Feedback.** While the pen is near, the active area is outlined thinly in the theme's line colour (`lineStrong`) and the outline fades when the pen leaves. Touching leaves a trail as a finger does.
- The pointer speed and acceleration settings do not apply to the pen.

Scrolling is phased like a Mac trackpad: the Mac sends began, changed and ended scroll events in whole pixels. The phone closes each scroll with an optional `se` key on a pointer packet (finger lift, cancel, drag start); if it is lost, the Mac ends the scroll after 150 ms of quiet. Direction follows the Mac's natural-scrolling setting (`com.apple.swipescrolldirection`), natural when unreadable. Not built: momentum after lift.

Every active contact gets an independent coloured fading trail and a contact dot, including both scrolling fingers. Trails are local feedback, bounded in memory, never connected across fingers, and never stored as note ink. Trail length follows the existing setting.

### Pointer and scroll response

The pad's **Tablet mode** sheet in Trackpad has **Pointer speed**, **Scroll speed** and **Finger trail**, and under **More** the two accelerations and the reset: Syncr-drawn sliders (themed rail/fill/thumb, 48dp targets and accessibility adjustment), with no numbers shown. The same controls are in phone **Settings → Tablet mode**.

| Control | Default | Range |
|---|---|---|
| Pointer speed | 3.0× | 0.5–8.0× |
| Pointer acceleration | 75% additional fast-swipe speed | 0–200% |
| Scroll speed | 4.0× | 0.5–12.0× |
| Scroll acceleration | 50% additional fast-swipe speed | 0–200% |

Base speeds are relative to the former 1dp → 1 Mac-point mapping, so existing installs without saved tuning immediately get faster defaults. Slow corrections use base speed; fast swipes smoothly add the selected acceleration (75% means up to 1.75× base speed). Set acceleration to 0% for constant gain. **Reset speeds** restores all four defaults.

Values save when the slider is released or adjusted through accessibility, survive restarts/rotation, and apply when returning to the pad. Acceleration uses dp/second, not distance per sample. Only the velocity estimate is smoothed; no extra frame queue or delayed movement is introduced. Contact changes, cancellation and tuning changes clear its history. This does not scale tap thresholds, clicks, drag/release state, trails or the pen. Boosted output remains within the existing ±2048-point wire bounds, with the same response convention on both axes.

### Mac approval and permissions

Choosing Trackpad requests local approval on the Mac. The Mac must allow that paired phone and have **System Settings → Privacy & Security → Accessibility → Syncr** enabled. The OS permission prompt is requested only after clicking Allow on the Mac, not on connection or startup. Once it is granted, Trackpad starts by itself (the Mac looks for two minutes; after that use **Ask again** on the phone). The permission belongs to the app's signature: run `sh code/mac/signing-identity.sh` once, so rebuilt local apps keep it. One connection may control the pointer at a time. Closing Trackpad or disconnecting ends its approval; reconnecting requires approval again.

Status distinguishes pairing/offline, waiting for the Mac's pointer state, Mac approval, Accessibility permission, and ready. Trackpad does not enable Pen's `pad` state, or create a note. There is no keyboard injection.

## Versioned pointer extension

The Wi-Fi link is version 2 (note sync and pen streams; ink and paths in canvas units only), the `version` the core's `wire_limits()` publishes; both apps must be the current build. Pointer support has its **own version 1**, advertised as a `pointerstate` after an authenticated welcome. Until it arrives the phone sends no pointer controls.

- `pointerstate`: `v`, `ready`, `message`, and `aspect` (the Mac screen the pen acts on, width over height) once the phone may control it (Mac → phone).
- `pointermode`: `v`, `on` (phone → Mac); explicit approval required for `on`.
- `pointer`: `v=1`, monotonic `seq`, bounded finite `dx/dy/sx/sy`, `buttons` (0 or left-held=1), `click` (0=none, 1=left, 2=right, 3=double-left/second-contact drag). Relative values are logical screen points, not backing pixels. The pen's packet has `ax`, `ay` instead of motion (see The pen).

Pointer controls use paired TCP with control-message priority, not the preview UDP path. Queued pointer packets are capped and expire after 200 ms; overflow/stall disables control rather than replay old clicks. Buttons are current state, never toggles. Cancel, mode changes, panels, background, resize and disconnect release an active drag. The Mac also ends a held drag after a 1.2-second input timeout; stationary drags send a 150-ms heartbeat. Permission loss refuses further input.

### Where each rule lives

A packet goes from the touch event into one queue (the link's control queue, stamped when `pointerInput` is called), is judged once when the link thread reaches it, and on the Mac goes from the connection's queue straight to the injector: it never waits for the Mac's main thread. The age limit and the queue cap are the core's (`link_timings()`: `pointer_max_age_ms` 200, `pointer_queue_max` 64); no copy is typed in Kotlin or Swift.

| Rule | Side | Where |
|---|---|---|
| Not sent unless connected, pointer mode wanted and the Mac said ready | Phone, link thread | `LinkSession.nextPointerSeq` |
| Waited over 200 ms since `pointerInput`, or over 64 waiting: every waiting packet is dropped, `pointermode` off goes in their place, pointer mode stays off until the app asks again (Retry), across reconnects. Judged when the packet can go: with nothing ahead of it on the stream (improve-v1 P3), so a packet held behind a stalled write is judged after the wait, not before | Phone, link thread | `SendScheduler.pointerPacket`, `LinkWishes.pointerExpired` |
| `pointermode` off drops the packets still waiting before it | Phone | `SendScheduler.sendControl` |
| Motion that waited is merged: same buttons, no click, no scroll end, not motion with scroll, within ±2048; a click or a scroll end is never merged or moved, and a packet that changes the buttons goes alone | Phone, link thread | `SendScheduler.merge` |
| Two waiting pen packets with the same button become the later one; a pen packet never merges with a finger's | Phone, link thread | `SendScheduler.merge` |
| `ts` is the time `pointerInput` was called (only when the Mac said `ptime`) | Phone | `SendScheduler.queuePointer` |
| Only after `welcome`, link v1 | Mac, connection queue | `LinkSession.handle` |
| Only the armed session; `seq` must rise | Mac, connection queue | `PointerInjector.receive` |
| Late: over 200 ms since the socket read, or since the phone's `ts` when `ptime` and a clock offset exist. A late packet moves, scrolls, presses and clicks nothing; a release and a scroll end still go through; the session carries on | Mac, connection queue | `PointerPacket.late`, `droppingLateMotion` |
| Accessibility asked every 100 ms, not per packet; once removed, packets are refused and the session ends | Mac, main (lease timer) | `RemotePointer.checkLease`, `PointerInjector.lease` |
| A held drag with no packet for 1.2 s ends the session; a scroll quiet for 150 ms is ended | Mac, main (lease timer) | `PointerInjector.lease`, `ScrollEmitter.tick` |
| Buttons and scroll released on disarm, close and lease expiry | Mac | `PointerInjector.disarm`, `releaseAll` |
| Consent, the Accessibility prompt, one phone at a time, resume after a drop | Mac, main | `RemotePointer.request` |

Gone: the phone's second queue (an inbox task per packet) with its own 64-packet cap and 200 ms check; the Mac's 200 ms rule across the hop to the main thread (which ended the session), and the hop itself. Touch moves are delivered as they arrive (`TrackpadView` asks for unbuffered dispatch), not once per display frame.
