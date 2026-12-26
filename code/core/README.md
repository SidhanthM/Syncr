# syncr-core

The Rust core behind the Syncr apps. It stores handwritten notes offline in SQLite, one file per note, and exposes them through UniFFI as Kotlin (`dev.syncr.core`, Android) and Swift (Mac). It also turns stored strokes into triangle meshes for hosts without an ink engine, and holds what both apps would otherwise each write: page layout rules, code colouring, and the Wi-Fi link's message codec, live ink, sync plan and timings.

Every write is one SQLite transaction. Every operation carries a canonical binary identity, so retries are idempotent. Nothing here invents sequencer-confirmed state: confirmed heads are always `null`.

## Module map

Paths are under `src/`. A feature with its own folder has `mod.rs` (its types, records and reducer) beside its helpers and tests.

| Module | Role |
|---|---|
| `lib.rs` | Crate root: `new_id`, `canvas_size`, re-exports |
| `types.rs` | FFI records and enums (commands, snapshots, receipts) |
| `ids.rs` | One type per kind of ID (`NoteId`, `SheetId`, `OperationId`, `AuthorId`, `MarkId`, `StreamId`) and the private `TargetKey` of the undo history's map |
| `error.rs` | `CoreError` (16 variants, each with `detail` and `retryable`) and its constructors; SQLite and I/O mapping |
| `library/mod.rs` | `SyncrLibrary`, `Note` and `open_library`: the whole exported surface. Each method delegates to one of the files below |
| `library/catalog.rs` | Scanning published notes and what a scan keeps of unchanged files, plus create, open, list and creation lookup |
| `library/note.rs` | An open note: the serialized writer, `submit`, the event ring, export and close |
| `library/gone.rs` | Deleted is gone: the delete for good, what the other device is told, what its delete does here, and emptying the old bin once |
| `library/trash.rs` | The old bin of earlier builds and the records of deletes |
| `library/notebooks.rs` | The notebook registry and `rename_notebook` |
| `library/sync.rs`, `library/delta.rs`, `link/types.rs` | Two-way sync: digest, merge, install, rebase, per-author heads and delta files; the sync records are in `link/types.rs` |
| `library/tests.rs`, `library/catalog_tests.rs`, `library/sync_tests.rs`, `library/failure_tests.rs` | Tests that drive `SyncrLibrary`: durability and the writer lock; which files a scan opens; what merge, delta, install and rebase do to notes, and recovery from a poisoned lock; crash and failure injection. Which note a side asks for or sends is `link/sync_plan_tests.rs`; the random convergence run and the threaded soak are `tests/sync_soak.rs` |
| `model/reducer.rs` | In-memory projection (`State`): applies commands and holds the per-author undo/redo stacks |
| `model/text.rs` | Text validation, mutations and compact splice inverses; a splice moves the block's anchors |
| `model/validation.rs` | Stateless admission checks: IDs, limits, bases, notebook names, affines |
| `model/canonical.rs` | SYNO v1 canonical operation bytes |
| `model/text_tests.rs`, `model/dependency_tests.rs` | Text and dependency tests |
| `model/pinned_tests.rs`, `model/effects_tests.rs` | Byte goldens. `pinned.txt`: canonical bytes of every command, a delta, the live-ink frames, commit chunks and a kept stroke's file. `effects_golden.txt`: the `mark_effects` rows a scripted run through `Note` writes. `history_error_tests.rs` beside them pins which error a refused undo gives |
| `pages/mod.rs` | Notes and canvases v1: page and canvas types and styles, the page reducer, waypoints, the auto-height page |
| `layout/pages.rs` | `layout_canvas_cards` (`canvas-cards-v1.json`) |
| `layout/flip.rs` | `page_rules()`, every page number the apps read |
| `layout/margin.rs` | `layout_margins` (vectors in `code/shared/layout/margin-v1.json`); no card lies on what the owner put at the side (`taken`) |
| `layout/ink.rs` | Handwriting beside typed text: `ink_home` when the pen lifts, `ink_ties`, `layout_ink` (vectors in `code/shared/layout/ink-v1.json`) |
| `layout/aside.rs` | Where a dragged answer stands: `aside_box`, `aside_drop` |
| `layout/handle.rs` | The handle of a dragged answer: `answer_handle`, `handle_shape` |
| `layout/spot.rs` | Where a drawing that stands free goes: `clear_spot`, the clear place nearest to where it is wanted, never on anything it is given |
| `companion/mod.rs` | Anchored companion items and settings: records, limits, reducer, anchors that follow splices |
| `companion/stand.rs` | What hangs from one anchor is one answer (`companion_answers`), and where it stands (`stand_command`) |
| `companion/threads.rs` | Threads, once for both apps: where a thread sits (`companion_threads`), the fixed words and default settings (`companion_words`), the ask and pin commands, the 4,000-character cut |
| `image/mod.rs` | Image marks: records, PNG/JPEG container checks, reducer |
| `ink_item/mod.rs` | The companion's drawings: `InkSketcher`, its events, the page a drawing is made on, and `synthesize_sketch` |
| `ink_item/free.rs` | A drawing given whole that stands free: `free_sketch`, and `check_drawing_lines` |
| `ink_item/edit.rs` | The owner's edits to a stored sketch: `edit_sketch` writes them into the record, synthesis applies them |
| `ink_item/lines.rs` | The drawing language: what a line means, read loosely, and the form a record keeps |
| `ink_sign.rs` | `written_sign`: a handwritten `?` or `=`, told from the shape of the last two strokes |
| `ink_item/wait.rs` | The words shown while the companion works: `wait_words` |
| `ink_item/waiting.rs` | The waiting pen: `wait_pen` gives the underline, the loops and the pencil's place at one moment, from the clock and the places |
| `ink_item/tidy.rs`, `geometry.rs` | The one placing rule: writing that something crosses moves to the nearest clear spot, or is written a little smaller |
| `ink_item/clusters.rs` | `stroke_clusters`: the owner's handwriting as numbered clusters of about a word each |
| `ink_item/glyphs.rs`, `hershey.rs` | Single-stroke lettering from the Hershey faces, with raised and lowered parts (acknowledgement in `ink_item/HERSHEY.md`) |
| `ink_item/pen.rs` | A path to stored samples, the same on every device, the pause rule between strokes, and `sketch_starts` (when each stroke starts) |
| `ink_item/prompt.rs` | `ink_prompt` (the text is `ink_prompt.txt`), `drawing_guide`, `build_sketch_query`, the user message both apps send, and `earlier_sketch`, the drawing a request may be a change of |
| `ink/brush.rs` | A brush's bytes, shared by canonical operations, the preview, stroke commits and the outbox |
| `ink/mesh.rs` | Deterministic stroke tessellation |
| `ink/oklch.rs` | Custom OKLCH ink to sRGB (vectors in `code/shared/colour/oklch-v1.json`) |
| `ink/samples.rs` | SYNS v1 sample blob codec |
| `ink/preview.rs` | Live-preview frame codec and the receiver state machine (no I/O; `mac-api.md` §3a) |
| `ink/commit.rs` | Durable stroke-commit chunking, CRC-32 and reassembly |
| `ink/ink_out.rs` | The phone's live ink: `InkStroke` (a stroke given once, its samples collected for the commit) and `InkOut` (frames encoded once, popped ready for the socket and the second path, numbered from `welcome`) |
| `ink/ink_in.rs` | The Mac's live ink: `InkIn` (stream frames, datagrams and Bluetooth payloads in, the paths' ordering, receiver and reassembler, wet meshes and events out) |
| `ink/ink_compact.rs` | The compact layout of the Bluetooth LE path |
| `link/wire.rs` | The link's control messages and `wire_limits()` (vectors in `code/shared/link-v0/`). `./syncr check rules` checks that each message has a case in both apps' dispatch |
| `link/wire_tests.rs` | The shared vectors, and what the corpus tables do not say: the published limits and nesting bounds, every wire name, string escapes, a few reader rules no table row reaches, the Mac text layout's size and its text stamp |
| `link/wire_corpus_tests.rs`, `link/corpus/` | What the codec does today, field by field: the bytes of every message and what the reader makes of malformed and hostile input. A table changes only with an intended change of behaviour (`SYNCR_BLESS=1 cargo test --locked wire_corpus`, then read its diff) |
| `link/link_policy.rs` | `link_timings()` and `LinkWatch`, the dead-link watch and clock offset |
| `link/sync_plan.rs` | `SyncPlan`: which note to ask for, announce and send, on both sides, and each step of an incoming file |
| `link/incoming.rs` | What an incoming file's chunks and end must add up to (table: `code/shared/link-v1/incoming-v1.json`) |
| `link/pair_link.rs` | The pairing link of the Mac's QR code: `parse_pair_link`, `pair_link_url`, `pair_host_allowed` (vectors: `code/shared/link-v1/pair-link-v1.json`) |
| `link/outbox.rs` | `StrokeOutbox`: the phone keeps each finished pad stroke until the Mac's verdict |
| `highlight.rs` | Code-block colouring with tree-sitter; vendored queries in `highlight/queries/` |
| `editor_rules.rs` | The slash command table and the typing throttle |
| `theme.rs` | Themes: ten named colours and a dark or light mark; the presets (`code/shared/themes.json`), the blended colours an app draws with (`theme_palette`), words that are hard to read (`theme_warnings`), typed hex codes, and a theme as text. The page is not a theme's: `code/shared/paper.json` |
| `store.rs` | The note SQLite file: schema, version check, log, projection, backup/export |
| `store_tests.rs` | The note file's one schema: what a new document holds, and a file of any other version refused and left byte for byte |
| `files.rs` | fsync, temporaries, no-overwrite rename publication, sidecars |
| `fault.rs` | Test-only crash and failure hooks (no-ops in release) |
| `panic_log.rs` | A panic hook that logs where, never note content |
| `*_tests.rs`, `*/tests.rs` | Unit tests that need crate internals, next to and named for the module they test: `ink/` has `ink_out_tests.rs`, `ink_in_tests.rs`, `ink_compact_tests.rs`, `preview_tests.rs`, `commit_tests.rs` and `bound_tests.rs` (the last value each narrow codec field takes); also `link/*_tests.rs`, `pages/tests.rs`, `companion/tests.rs`, `companion/golden_tests.rs`, `image/tests.rs`, `layout/*_tests.rs`, `highlight_tests.rs` |
| `test_support/` | The fixtures those tests share: `ids.rs` (numbered IDs, hex), `notes.rs` (libraries, commands, copies), `ink.rs` (brushes, sample blobs, the live-ink frames and shared vectors), `sync.rs` (a `Dialogue`: one side's `SyncPlan` with its peer and platform scripted, and what it sent, stored and refused), and `poison` in `mod.rs`. `tests/common/` is the same for `tests/` and `benches/`, which see the exported surface only |

UniFFI emits metadata in symbol order per codegen unit. Moving an `#[uniffi::export]` item, or a `uniffi::Object` derive, to another module therefore reorders the generated bindings, and changes the checksums of every export that module (or a type it holds) touches, as the regroup into folders did. Move them only together with regenerated bindings.

## Public API

Every fallible call returns `CoreResult<T>`, which is `CoreException` in Kotlin. IDs are canonical uppercase ULID strings.

In Rust each kind of ID is its own type, so one cannot be passed for another. It is a transparent wrapper of the text: stored, canonical and wire bytes are those of the string. In Kotlin and Swift each is a type alias of `String` (`typealias NoteId = String`), so the apps get no such check. `new_id()` returns plain text for whatever the caller is making. Text becomes an ID only where the code writes the conversion out, and the types do not validate it. The link's own records (`NoteEntry`, the sync plan, wire messages) keep plain strings.

**Free functions**

| Area | Functions |
|---|---|
| Library and documents | `new_id`, `open_library`, `canvas_size`, `document_extension`, `document_file_name` |
| Ink | `encode_samples`, `decode_samples`, `ink_numbers`, `default_stroke_style`, `stroke_style_min_size`, `tessellate_stroke`, `mesh_renderer_version` |
| Custom ink (vectors in `code/shared/colour/oklch-v1.json`) | `oklch_to_srgb`, `oklch_gamut_map`, `oklch_max_chroma`, `oklch_uses_theme_ink`, `resolve_custom_ink` |
| Pages and layout | `page_rules`, `layout_canvas_cards`, `layout_margins`, `ink_home`, `ink_ties`, `layout_ink`, `aside_box`, `aside_drop`, `answer_handle`, `handle_shape`, `clear_spot` |
| Companion threads | `companion_words`, `companion_threads`, `ask_thread_command`, `margin_state_command`, `clip_ask_text`, `companion_answers`, `stand_command` |
| Companion ink | `ink_prompt`, `drawing_guide`, `free_sketch`, `check_drawing_lines`, `build_sketch_query`, `build_sketch_prompt_text`, `earlier_sketch`, `sketch_lines`, `sketch_stands_free`, `sketch_starts`, `sketch_pens`, `wait_words`, `wait_pen`, `wait_hop_ms`, `written_sign`, `synthesize_sketch`, `edit_sketch`, `stroke_clusters`; the `InkSketcher` object (`new`, `feed`, `finish`) |
| Code, editor | `highlight_code`, `slash_commands`, `typing_throttle` |
| Link | `wire_limits`, `link_timings`, `parse_pair_link`, `pair_link_url`, `pair_host_allowed`, `encode_link_message`, `encode_link_message_framed`, `decode_link_message`, `layout_text_stamp`, `encode_preview_frame`, `decode_preview_frame`, `encode_stroke_commit`, `bluetooth_ink_layout`, `encode_bluetooth_ink`, `decode_bluetooth_ink` |

**Link objects:** `InkStroke` and `InkOut` (the phone's live ink), `InkIn` (the Mac's), `StrokeOutbox`, `LinkWatch`, `SyncPlan` with its `SyncMemory`.

**An incoming file.** After `AcceptFile` the platform stages the file and gives `SyncPlan` each step: `incoming_chunk(xfer, index, len)` before writing a chunk, `incoming_end(xfer)` at `file_end`, then `incoming_hashed(xfer, sha256)` with the hash of what it wrote. Each returns an `IncomingStep`: `Ignore` (stale), `Take` (write, hash, or run its actions, the `Apply`) or `Refused` (delete the staged file, then run its actions). `incoming_failed` is for the platform's own failures (`staging`, `write`, a chunk message it cannot read). A hash for a file whose end was not taken is an `InvalidInput` `CoreError` that changes nothing. Everywhere else a call the plan does not expect is stale or repeated, and returns nothing.

**`SyncrLibrary`** (one writer per root; calls are serialized)

| Area | Methods |
|---|---|
| Notes | `author_id`, `list_notes`, `create_note`, `open_note`, `lookup_creation` |
| Deleted for good | `delete_note_forever`, `deletes_to_send`, `apply_peer_delete`, `take_back_note`, `kept_notes`, `dismiss_kept`, `gone_notes` |
| Notebooks | `list_notebooks` (each with its `glyph`), `create_notebook`, `set_notebook_glyph`, `delete_notebook`, `rename_notebook` |
| Sync | `install_copy`, `rebase_onto_copy`, `note_sync_digest`, `note_sync_heads` |

**`Note`** (concurrent `open_note` calls share one live handle): `snapshot`, `stroke_target` (whether a stroke is in the note, its kind and sheets, without lifting the snapshot's strokes across the binding), `get_samples`, `get_image_bytes`, `submit`, `lookup_operation`, `changes_since`, `export_copy`, `close_note`; for sync `sync_digest`, `sync_heads`, `merge_copy`, `export_delta`, `merge_delta`; for the companion `agent_author_id`, `agent_snapshot`, `submit_agent`.

**Commands** (`CommandBody`):
- `Marks`: 1–1024 unique stroke, text, page or companion item mutations, applied atomically. `SetCompanionItem` puts a companion item in the same undo step as marks: a sketch with its strokes. Strokes: `AddStroke` / `DeleteStroke` / `RestoreStroke` / `TransformStroke` / `RestyleStroke`. Text: `AddText` / `SpliceText` / `SetTextWidth` / `DeleteText` / `RestoreText` / `TransformText` / `RestyleText`. The exact text API is in the bindings under `generated/`; the canonical tags are under [SYNO v1 canonical bytes](#syno-v1-canonical-bytes).
- Pages (Note only): `AddPage` / `ResizePage` / `MovePage` / `DeletePage` / `RestorePage`, inside `Marks`, so a page action plus its content transforms is one undo step. A new page's sheet ID may not be a sheet's or any mark's, nor a new mark's ID a sheet's other than the note's first (`IdCollision`). See "Notes and canvases" below.
- `SetPageStyle` (Note), `SetCanvasBackground` and `SetWaypoints` (Canvas): each on its own head, outside undo.
- `RenameNote`, `SetNotebook`, `SetArchived`: on the metadata head, outside ink undo.
- `CompanionMarks` (anchors, margin notes, thread messages) and `ImageMarks` (add, delete, restore, move, mark seen): undoable, except mark seen. An item hangs from another (note, sketch and picture from an anchor, a message from a note, a placed image from its anchor): an edit made here needs that parent live, a merge or replay only needs it to be there, and `snapshot()` reads what hangs from a removed item as removed too. `SetCompanionSettings`: on its own head, outside undo.
- `Undo`, `Redo`: on the step the snapshot offers (`undo_target`, `redo_target`): the author's newest one whose entities no other author has changed since. A step from before another author's change is out of reach for good, also once the author's steps after that change are undone (`History::since`), and so is an older step on anything that a step out of reach changed. In a projection from a build that did not keep `since`, this counts from the newest step on each entity that another author changed too. After `SyncrLibrary::begin_session`, steps made before it are not offered either; the log keeps them. The Mac calls it, the phone does not.
- `CompanionBody::Stand` (where an answer stands: in the text, folded or aside) and `CompanionBody::Ink` (the words a stroke was written by) hang from an anchor. A change is always a new record and the newest head wins, so two devices offline are never refused. An anchor also says why Syncr began its answer by itself (`began`; none when the owner asked), kept from when it is first stored.
- `CompanionBody::Picture` (SVG) was made by builds before ink. The core still reads, merges and syncs it and never looks at the source; no app shows it, and `submit_agent` adds or changes neither one nor its embed line.

**Rules every caller relies on**
- **Idempotency.** Retrying an operation ID with identical canonical bytes returns the original receipt with `duplicate = true`. Different bytes give `IdCollision`. This holds after restarts and for deleted notes.
- **Bases and dependencies.** A base must equal the entity's current head, and that head must be listed in `dependencies`; every dependency must already be committed. `AddStroke` depends on its sheet's `creation_operation_id`. Undo and redo use the snapshot's `undo_dependencies` / `redo_dependencies`. Stale input gives `StaleBase` or `MissingDependency` and changes nothing.
- **`close_note()`** stores the projection if it is due (see Storage layout), checkpoints the WAL, syncs the directory and closes. It is fallible: on error the handle stays usable. Kotlin's `AutoCloseable.close()` only releases the FFI reference.
- **Events.** Each open handle keeps the last 256 events. `changes_since` pages them, with a limit of 1–256. A foreign or expired cursor gives `ResyncRequired`, and so does any cursor after a reopen.
- **Errors.** `detail` is a fixed safe string: no paths, SQL text or note content. Only `StorageFull`, `StorageIo` and `NoteLocked` are retryable.

## Notes and canvases (v1)

A document is a **Note** (paged) or a **Canvas** (one unbounded sheet), fixed at creation by `CreateNoteRequest.kind`. UniFFI cannot default an enum, so every constructor names `kind`.

- **Pages are sheets with a size.** Strokes, text and pictures stay sheet-local, so moving, resizing or deleting a page carries its content. `snapshot().pages` lists the pages in order, tombstoned ones included in place. Each side is 76..15238 units. `DeletePage` refuses the last live page with `InvalidInput` "A note must keep at least one page.". Undo and redo cover every page mutation.
- **A new Note has one auto-height page**: its first sheet, 4800 wide, `height = max(3000, content_bottom + 1000)`. `ResizePage` on it clears `auto_height` and applies the normal size limits. `content_bottom` is the lowest live stroke edge (sample bounds, transform and half the brush width), picture bottom (canvas placements) and text bottom on that page. **Text height is an estimate** (the core cannot measure type): font 36/48/72 units for Small/Medium/Large, 1.4 line height, 0.55 font per character, hard breaks counted. Sample bounds are read from the `samples` table once per stroke and cached per open note.
- **Styles.** `SetPageStyle` without `sheet_id` is the note's; with it, that page's override, which replaces the note's as a whole. The apps read none of these styles; the views carry `PageView.style` and `PageStyleView.style` as stored. A Canvas background defaults to Grid, rgba(150,150,150,64), 82.6, theme paper. Waypoints: at most 100, names 1..48 characters, a later same-name entry (case-insensitive) replaces the earlier one in place. Each of note style, page style, canvas background and waypoints has its own head, so they never conflict with a page edit or a rename. The initial head is the creation operation.
- **Last view is not stored in the note.**
- **Sync.** Kind travels in the creation operation; new commands are ordinary operations in the log. Conflicts are rejected on the merger as `stale base`, so the Mac's copy wins as in sync v1.

## Storage layout

```
<root>/
  .syncr-writer.lock                    advisory exclusive lock (fs2)
  library.sqlite3                       user_version 4: installation, notebooks, notebook_glyphs (this device only), purged, kept
  <NOTE_ID>.snote, <NOTE_ID>.scanvas    one Note or Canvas
  .trash/<NOTE_ID>.<deleted_ms>.<ext>   left from the old bin: only a file that could not be removed
  .deleting/<NOTE_ID>.<ms>.<ext>        a delete for good not yet finished; the next start finishes it
  .backups/<NOTE_ID>.rebase.<ms>.<ext>  copy taken before a rebase
  .core-panic.log                       bounded panic log
  .syncr-create-*, .syncr-rebase-*, .backups/.syncr-backup-*   crash leftovers, removed on open
```

Any `.snote` or `.scanvas` file directly in the root is scanned. Nothing else is a document: a `.syncr` file there or in `.trash/` is ignored and left as it is.

A document file is SQLite with `application_id = 0x53594e43` ("SYNC") and `user_version = 10`, the one note schema; every table is created with the file (`store.rs`). Nothing is upgraded. A file below 10 (anything an earlier core wrote) or above it is refused with `UnsupportedVersion` before anything is written, and one left in `.trash/` is never removed. A file of version 10 that holds anything but those tables (a trigger, view, index or table of its own) is refused as not a Syncr note: its SQL would run inside the next edit. The tables:
- `document`: the projection as JSON, including the undo/redo stacks. It is stored with every 64th commit, with the first commit 10 s after the last store, on export (so every copy that leaves the library has a current one), and on close **only when one of those two is due or the payloads logged after it are heavy**: at least an eighth of the projection's size and at least 64 KiB (typed text is in its payload). A closed note is left up to 63 light commits behind its log. Opening stores nothing. Every reader catches up from the log (`store::load`), so a note closed behind, copied as a file (there is no WAL beside it) or reopened after a kill reads complete; the first commit that makes it 64 behind stores it. The heavy rule bounds what that catch-up costs, which every `open_note` pays, as do the first scan after the file changes and the first of a process.
- `operations`: the immutable log. It stores the operation's identity (a creation's canonical bytes; a command's sealed bytes, below), the JSON payload (the command without its stroke samples and picture bytes, which have tables of their own), the original receipt, the local sequence as a big-endian BLOB, and `committed_at_ms`, which is display only.
- `samples`: exact SYNS bytes per mark.
- `mark_effects`: exact before and after stroke states per operation.
- `text_effects`: added text views or compact before/after property/splice edits per operation. Text blocks are also in the document projection and have persistent inverse-edit history.
- `images`: image bytes, which payload JSON leaves out.

Published note files are authoritative. A library made by an earlier core also has a `notes` table, a cache that nothing reads or writes.

**Scans.** `list_notes`, `open_note`, `create_note`, closed-note digest and heads reads and the notebook and delete calls look at every document in the root. A scan keeps, per path, what it read of the file (id, title, sequence, notebook, kind, archived, creation, times) with the file's size, inode, modification time and change time (ns), in memory, for the life of the library. A note open in this process is answered by its live handle; while its writer holds the handle (a commit holds it across its fsync) the scan does not wait but reads the file read-only, which gives what is committed so far, and keeps nothing of that reading. A closed file is opened again only when its size, inode or either time differ, when a `-journal` or a WAL with frames in it is beside it (an empty `-wal`, which a read-only open leaves, holds nothing), when it had been written or changed less than 100 ms before it was read (a file system's clock steps, so such a time cannot vouch for the content), or when `open_note` needs the whole projection. Opening a note forgets what was kept of its file, so the first scan after its handle goes reads it. The modification time can be put back (`cp -p`, `touch -r`) and the change time cannot, so a rewrite in place is seen even when it keeps the size and restores the time.

**Durability rules**
- Notes run in WAL with `synchronous = FULL`. A receipt exists only after `COMMIT`.
- Creation writes a DELETE-journal database at `.syncr-create-<ULID>`, fsyncs it, and publishes it with a **no-overwrite rename**: `renameat2(RENAME_NOREPLACE)` as a raw syscall on Linux/Android, `renamex_np(RENAME_EXCL)` on macOS. It then fsyncs the directory. It never uses hard links, which Android's SELinux denies in app data, and never falls back to check-then-rename. An unsupported filesystem gives non-retryable `StorageIo`.
- Export, `install_copy` and the rebase backup use SQLite online backup and `integrity_check`, then the same publication. A delta file is written beside its destination and published the same way, so it never overwrites.
- A delete folds the WAL into the main file, does one no-overwrite rename into `.deleting/`, syncing both directories, records the delete with its heads, then removes the note's backups and file. A start finishes whatever is left there, unless that note is in the library again.
- The first start of a version 4 library empties `.trash/` without asking: each file is purged, one that is also in the library or cannot be removed stays, and version 4 is written only after the last one. Nothing clears `purged` but `take_back_note`, and only for a record with heads.

## Deletes between devices

Each side sends `gone` (every record with heads) on each connection and after each delete: `SyncPlan::local_deletes(library.deletes_to_send())`. A record without heads (made before version 4, the emptied bin included) is never sent: the other copy of such a note may be the only one.

The receiver calls `apply_peer_delete`. `Removed`: gone there too. `Open`: close the note and call again. `Kept`: the copy has writing the delete does not cover (an author it never had, a newer operation, or more operations from one; never a digest), so it answers `kept`; the sender then calls `take_back_note`, and `SyncPlan::ask_for_kept` for those it took back. `Nothing`: not there, or heads that cannot be judged, and then the note stays. A note that cannot be read is moved by neither side's delete: it stays, and the call returns why.
- Older library versions are readable; note files of another version are not (above).

## Companion ink

**The drawing language.** Everything the companion draws is lines of text, one element a line, whatever it is a drawing of. There are no kinds of drawing: the model decides what goes where, and the core holds the same few rules for all of it.

| Line | Meaning |
|---|---|
| `SAY sentence` | What the companion says while the lines after it are drawn. Each one begins a stage |
| `AT number` | The lines after it are measured from that numbered mark of the owner's handwriting |
| `T x y size text` | Writing, centred on x, y; `size` is the height of its capitals; `^` raises and `_` lowers what follows |
| `L x y x y …` | A straight line through points |
| `C x y x1 y1 x2 y2 x3 y3 …` | A curve: a start, then two control points and an end for each cubic piece |
| `O x y rx ry` | An oval |
| `D x y` | A dot |
| `SOFT` in front of a line | It is drawn in the one quiet grey (`oklch(0.56 0.008 85)`) |

Every line and letter uses the small brush, and a straight line the fineliner, so that it stays even. A record begins with `PEN FINE`; one without was kept before that pen, and `synthesize_sketch` pens it as it was (medium, swelling), so a finished drawing keeps its ink. A second line, `PEN INK`, says that a pinned drawing stands free: it is drawn as a drawing under text is, in the page's own ink and with several hands, not as marks on handwriting (`sketch_stands_free`). A build from before that line shows it red, in the same place. `sketch_lines(body)` gives a record's lines without those two and without what was erased.

One unit is one canvas unit, y goes down, and the page is 1000 across, or as wide as the text column where that is narrower. `lines.rs` reads loosely (commas, quotes, a stray letter inside a line, prose around the drawing) and drops what it cannot read; nothing a model sends is an error by itself.

**Drawing.** Give `InkSketcher` a `SketchRequest` and feed it the answer's bytes as they arrive, however they are cut. Each line is drawn as soon as it ends and stays where it is:

| Event | Meaning |
|---|---|
| `Say` | A stage begins, with its caption |
| `Drawn` | One element: its line (for a redirect, see below) and its strokes |
| `Room` | The room the drawing takes under its text, each time it needs more. It grows in steps; the top never moves |
| `Done` | The `CompanionBody::Sketch` to store |
| `Refused` | Nothing was drawn (the model answered `NONE` or in words), or there was far too much: drop every stroke and answer in words |

`tidy.rs` has the only placing rule. Only the pen knows how wide its letters are, so writing that a line, other writing or the owner's own ink crosses moves to the nearest clear spot, is written smaller (down to 0.7 of its size), or a little of both; a line that ends just inside a letter moves nothing, writing in a closed shape stays in it, and writing wider than the ring round it is written to fit. `finish()` applies the rule once more against everything, since a line may arrive after the writing it crosses. So the stored drawing can differ a little from the one that played; hosts replace the playing strokes with `synthesize_sketch` of the record.

**Playing.** Each `SketchStroke` has a `lane`: the strokes of a lane are drawn in order by one hand, lanes at the same time, and `delay_ms` is the pause after the stroke before it in the lane. A picture goes round `sketch_pens()` hands; from the first writing on, and for marks on handwriting, one hand draws everything in order, so that it can be followed. Hosts give `sketch_starts` one `SketchBeat` for each stroke, in the order received, and play each from the time it returns; a stage (`step`) waits for the one before it.

**The record** keeps the lines in their final places, a seed, the offset of the page's corner and `pinned`, and no strokes. The host stores a finished sketch with one two-mutation `Marks` command (`SetCompanionItem` for the anchor and the sketch), so removing it is a single undoable tombstone. `synthesize_sketch(body, column_x, anchor_y)` pens it anew, the same way every time, and gives the strokes, the bounds and the captions. Hosts call it once for each item head at `(0, 0)`, cache the meshes and draw them at the anchored paragraph's live position, without ever writing strokes into the note. A pinned sketch ignores both numbers. `edits` name strokes by number, so the letters and the pen may not change once sketches are stored, unless the record says which it was made with.

**A change to a drawing.** `earlier_sketch(items, block_id, at)` gives the lines of the nearest sketch hung at or above a place in a text, without what the owner erased whole. Pass them as `SketchQueryInput::earlier`: the model then answers with all the lines of the new drawing and keeps the pose of what still fits. While a drawing is still arriving, pass the `Drawn` lines so far instead.

`submit_agent` takes `Marks` of `AddStroke` and `SetCompanionItem`, and `DeleteStroke` or `TransformStroke` of strokes the companion made. It changes (here or by `CompanionMarks`) only companion items the companion wrote; a new item may refer to the user's. It neither writes sketch `edits` nor changes or removes a sketch that holds any.

The owner's edits stay in the record, so an edited sketch still follows the text and keeps its room. Each `SketchStroke` carries `index` (its place with no edits) and `piece` (which part of a cut stroke), which name it while the record is unchanged; `mark_id` is new at every synthesis. `edit_sketch(body, column_x, anchor_y, changes)` returns the record with one gesture written in (`Replace` with the pieces the eraser left, or none; `Transform`; `Restyle`), in the coordinates that `column_x` and `anchor_y` were synthesized at, for one owner `SetCompanionItem` with the item's head as base. A record left drawing nothing should be removed instead. `bounds` holds every edited stroke as well as the drawing, so it grows with a part dragged lower and does not shrink on erase. A `Transform` moves points and leaves the line width to the brush. A sketch record may be 1 MiB (what an operation carries); pieces' samples are base64 in its JSON, and `edit_sketch` refuses a gesture that would pass it. `submit_agent` refuses to change an item the owner removed, or to remove or retarget the anchor of a live sketch with edits.

**A whole drawing that stands free.** For a drawing given all at once by someone who is not answering over handwriting. `drawing_guide()` tells them how to write it: `ink_prompt()` without its end, on an earlier drawing, marks and `NONE`. `free_sketch(anchor_id, lines, seed, card_width, card_height, spot)` reads it, measures it, asks `clear_spot` for the place of the drawing with the card under it (`spot.width` and `spot.height` are not read), and gives the pinned `PEN INK` record and the bounds of its ink. It refuses what `InkSketcher` refuses, an `AT` line and lines that draw nothing, each with a reason that says what to do. `InkSketcher` itself passes over what follows an `AT` with no such mark, so a host that gets a whole drawing to hang under text calls `check_drawing_lines(lines)` first.

**Marks on handwriting:**

1. `stroke_clusters(strokes, companion, region)`, off the pen's path: `strokes` are the sheet's live strokes (`mark_id`, `author_id`, whether a highlighter, and the box round each as drawn, in canvas units), `companion` is the note's `agent_author_id()`, `region` is the looped or chosen rectangle. It reads and locks nothing. At most 24 clusters come back, numbered from 1 in reading order.
2. Render the picture of `region`, padded by 48 units for the tags, and write each cluster's bare `number` in its `tag` square.
3. Send the picture with `ink_prompt()` and `build_sketch_query`, whose `SketchRequest` has `clusters` set to what step 1 gave and `obstacles` to the strokes outside them: the message then says where each mark is, how far the page reaches and how large to write.
4. Give `InkSketcher` the same request. Its `anchor_y` is not used, the ink is the accent colour, and the record is `pinned`: it stays on the handwriting and takes no room under a paragraph.
5. Store it hung from a `Canvas` anchor over the region.

**Sketches of older builds** were stored by the kind of drawing they were, with the layout left to the core. They read, merge and sync as `CompanionBody::OldSketch`, whose JSON is unchanged (`fixtures/sketch-v1/`), but nothing can draw them any more and the companion cannot add one. The note schema stays `user_version = 10`. A core from before the drawing language cannot read a note that holds a new sketch.

## SYNO v1 canonical bytes

Integers are little-endian. Strings are a `u32` byte length plus UTF-8. Lists are a `u32` count plus their entries. Tags are `u8`. Every operation starts with `SYNO` and `u16 1`. The log stores a command sealed: `SYNH`, `u16 1`, then the SHA-256 of its canonical bytes, so samples and picture bytes are not kept twice.

- **Creation**: tag `4`, then the strings `note_id, author_id, operation_id, first_sheet_id, title`, an optional notebook and the kind byte (Note `0`, Canvas `1`). A retry matches only the same bytes.
- **Command**: tag `1`, then the strings `note_id, author_id, operation_id`, then the sorted, deduplicated dependency list, then the body.
- **Body**: Marks `0` + mutation list; RenameNote `3` + title + base; Undo `4` / Redo `5` + target ID; SetNotebook `6` + optional + base; SetArchived `7` + `u8` + base; SetCompanionSettings `9`, CompanionMarks `8`, ImageMarks `10`; SetPageStyle `11` + optional sheet ID + pattern `u8` (None `0`, Lines `1`, Dots `2`, Grid `3`) + optional rgba (`0`, or `1` + 4 bytes) paper + optional rgba pattern colour + optional `f32` spacing (`0`, or `1` + bits) + base; SetCanvasBackground `12` + pattern + optional rgba colour + optional `f32` spacing + optional rgba paper + base; SetWaypoints `13` + list of (name string + `f32` cx, cy, zoom bits) + base.
- **Mutation**: Add `0` + mark ID + sheet ID + `u32` length + SYNS bytes + brush; Delete `1` / Restore `2` + mark ID + base; Transform `3` + mark ID + base + six `f64` bit patterns `[a,b,c,d,tx,ty]`; Restyle `4` + mark ID + base + brush.
- **Companion item mutation** (inside Marks): `17` + item ID + base + `u8` tombstone + the body as its JSON, the layout `CompanionMarks` gives each item.
- **Companion JSON**: companion bodies and settings are in SYNO as their serde JSON, so their field names and order are part of identity.
- **Optional**: `0` for none, or `1` + string. **Base**: Absent `0`, Operation `1` + ID, Confirmed `2` + `u64`. **Brush** (`brush.rs`, also the preview Begin and stroke-commit wire): family byte (Pen/Fountain `0`, Highlighter `1`, Pen/Ballpoint `2`, Pen/Fineliner `3`; `|0x10` = a feel block follows), size (Small `0`, Medium `1`, Large `2`), colour (Ink `0`, Red `1`, Green `2`, Blue `3`, Orange `4`; `5` = custom OKLCH ink followed by three f32 l, c, h), then the optional feel block (pressure u8, smoothing u8, taper u8). A plain brush is the original three bytes.
- **Page mutation tags** (inside Marks): AddPage `12` + sheet ID + optional `after` + `f32` width, height bits; ResizePage `13` + sheet ID + base + width, height; MovePage `14` + sheet ID + base + optional `after`; DeletePage `15` / RestorePage `16` + sheet ID + base.
- **Text mutation tags**: AddText `5`, SpliceText `6`, SetTextWidth `7`, DeleteText `8`, RestoreText `9`, TransformText `10`, RestyleText `11`. `Encoder::mutation` in `src/model/canonical.rs` writes the full byte layouts. Existing tags are unchanged.
- **Budgets**: 256 KiB for everything except sample/text payload bytes (room for 1,024 marks, each with an operation to depend on), under 64 KiB for one string of it, 16 MiB of sample bytes and independently 16 MiB of text bytes per gesture. Each text block/result/insertion is at most 1 MiB; at most 10,000 blocks including tombstones. `-0.0` and `0.0` are different operations.

The SYNS sample layout is documented at the top of `src/ink/samples.rs`.

## Build, test, bindings

From `code/core/` (`./syncr check core` runs the first three, in this order):

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
bash -n scripts/*.sh

# Kotlin + Swift bindings and host dylib. Each pair is smoke-tested (examples/) before it is published to generated/.
JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home scripts/generate-bindings.sh

# Android arm64 release .so -> generated/jniLibs/arm64-v8a/ (checks the ELF and every generated JNI symbol)
ANDROID_NDK_HOME=$HOME/Library/Android/sdk/ndk/28.2.13676358 scripts/build-android.sh arm64-v8a
```

Outputs:
- `generated/kotlin/dev/syncr/core/syncr_core.kt`
- `generated/swift/`
- `generated/host/libsyncr_core.dylib`
- `generated/jniLibs/arm64-v8a/libsyncr_core.so`

Never edit generated code. The scripts download and install nothing themselves; rustup fetches the toolchain and Android target in `rust-toolchain.toml` on the first cargo run. The Kotlin smoke test takes its jars from the Gradle distribution the Android wrapper names; if the compiler is elsewhere, set `KOTLIN_COMPILER_LIB`, and set `JNA_JAR` likewise for JNA.

**Benchmarks** are timing printouts, not tests: `harness = false` targets in `benches/` that build optimised and print to the terminal. `./syncr check core` lints them and does not run them.

```sh
cargo bench --locked --bench library_cost      # the library calls with 200 notes on the shelf: list, open, closed digest and heads, create
cargo bench --locked --bench ink_cost          # per frame of a long stroke: InkOut::samples + pop; InkIn::accept_stream + wet_take
cargo bench --locked --bench typed_sync_cost   # one synced keystroke, and the Mac's stroke save (about 40 s; `-- typed` or `-- save` for one)
```

`ink_cost` gives each figure as the median over 30 passes, so two runs on a quiet machine agree to about 1%. It times the Rust calls only, not what UniFFI adds to each call from Kotlin or Swift.

The crash tests re-run the test binary as a child process (`library::failure_tests::crash_probe`) with `SYNCR_CRASH_STAGE` set. The hooks compile only under `cfg(test)`.

## Version pins

| Component | Version |
|---|---|
| Rust | rustc 1.94.1 (`rust-toolchain.toml`, used locally and in CI), edition 2024, `rust-version = 1.94` |
| UniFFI (runtime and bindgen) | `=0.32.2`; the generator is behind the `bindgen` feature |
| SQLite | `rusqlite =0.42.0` (`bundled`, `backup`), `libsqlite3-sys 0.40.0` |
| Runtime crates | `thiserror =2.0.18`, `ulid =3.0.0`, `fs2 =0.4.3`, `serde =1.0.228`, `serde_json =1.0.149` (`float_roundtrip`), `libc =0.2.191` |
| Test crates | `base64 =0.22.1`, `tempfile =3.27.0` |
| Highlighting | `tree-sitter` and `tree-sitter-highlight` `=0.26.13`; default grammars Python `=0.25.0`, C `=0.24.2`, C++ `=0.23.4`, Java `=0.23.5`; optional ones are pinned in `Cargo.toml` |
| Host smoke | Kotlin 2.2.20 (from Gradle 9.2.1), JNA 5.17.0, JVM target 17, JDK 21; Swift from Command Line Tools |
| Android | NDK 28.2.13676358 (r28c), `aarch64-linux-android`, API 26, `arm64-v8a` only |

`Cargo.lock` is committed. Always build with `--locked`.

## Known limits

- **Discovery looks at every note file on each library call,** and the first scan of a process opens each. There is no history pruning or log compaction. The log grows forever.
- **One bad file in the root breaks the library.** An unreadable document there, or one of another note version, makes scans fail with a typed error instead of hiding the note. Two files with one note ID and the same extension, for example an export saved into the root, give `IdCollision`; under both extensions the `.snote` file is used.
- **A file in `.trash/` that cannot be read** (damaged, or of another schema version) keeps its ID reserved. A damaged one is removed when the bin is emptied; a note of another version stays.
- **The writer lock is advisory.** Roots and export paths must be app-private filesystem paths. SAF `content:` URIs are rejected. There is no encryption, and purge is not secure erasure.
- **Crash coverage is limited.** Crash tests kill a child process at named points on the host filesystem. They do not cover power loss, mid-fsync failure or Android storage hardware. An I/O error after publication can lose a reply for a committed note; query or retry the original ID.
- **Sync is a merge of operation logs.** An operation the other copy refuses is reported, not applied. A delete made in the old bin did not travel: the note stays on the other device and is not asked for or sent back. There is no sequencer: no adoption and no confirmed revisions.
- **The mesh approximates AndroidX Ink.** Pixel parity is not claimed. Hulls overlap, so translucent ink needs `discard_self_overlap`. Tilt and orientation are ignored. Bump `MESH_RENDERER_VERSION` whenever output changes; the pinned hash test enforces it.
- **The Android library is checked by symbols only.** `build-android.sh` checks the ELF and the symbol names; nothing in this crate loads it on a device.
