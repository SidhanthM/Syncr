# SyncrCompanion

Dependency-free macOS 13+ SwiftPM package with no AppKit or core dependency. The engine is the only way to ask: the v1 tool-call requests, session and primitive renderer are gone. The companion answers in words only: there are no SVG pictures. Public API changes: [API-CHANGES.md](API-CHANGES.md).

```sh
cd code/companion
swift build
(cd ../companion-helper && npm ci && npm test)   # the pi-ai helper; the checks below run it
swift run SyncrCompanionChecks
swift run SyncrJudge                       # offline functional fixtures, no credentials/network
swift run SyncrJudge --help
```

`SyncrCompanionChecks` is a registry of named checks (`SyncrCheckKit`, which the Mac's checks use too): it runs them all and prints one `FAILED <name>: <reason>` line for each that failed. `--list` shows the names, `--only <pattern>` runs the check of that name, else every check whose name contains it.

## One engine per open note

`CompanionEngine` is an actor. Supply a provider, separate gate/answer/ink `ModelSettings`, an app-state folder and a budget. `events(for:at:confirmedBudget:ink:)` accepts `.ask(RequestInput)`, `.reply(RequestInput)`, `.pause(RequestInput)` or `.sketch(RequestInput)` and returns an `AsyncStream<EngineOutput>`. All note text, selection/changed UTF-8 byte spans, threads, Tell, reader and images arrive as plain values. All proposed additions leave as plain values. There is no note-write path in this package.

- At most one pass; a concurrent explicit ask fails clearly. Ineligible pauses produce an empty stream without constructing a request or launching transport.
- Output includes first-token timing, provisional margin/reply text, validated complete items, gate decisions and separately categorized token usage.
- **Host transaction rule:** show complete `.item`s immediately, but stage their writes until `.finished`. On `.failed`, the complete validated prefix may be committed; on `.cancelled`, discard the entire pass's staged additions. This preserves the cancellation requirement that the note is unchanged apart from the user's typing. Never store `.textPreview`; a nil one clears the preview. Recheck note identity/mode/generation at the host boundary. An engine cannot undo writes a host prematurely committed.
- Call `activity(at:)` for typing/ink changes: what was asked for goes on, and only a pass Syncr began by itself that has not started to write is dropped. `cancel()` is Stop. Use `idleActivity(at:)` for movement without changes. Cancel/close on note switch, Off or shutdown. The engine never invokes MainActor. Do not await it, snapshot images, or perform disk/network work on the pen's path.
- `lastRequest` is the actual selected route's body/commands without authentication, with images represented by MIME, byte size and SHA-256 instead of bytes. Request objects retain image bytes only to send them.
- Cache order: standing instructions, unchanged note, changed passage and dynamic metadata/images, so each route keeps the same stable prefix. `Usage` separates uncached input, output, cache reads and writes.

### Response framing (v2)

JSON headers are strict single-line objects terminated by LF. No Markdown fences, duplicate/unknown keys, unknown types, NUL or unresolved anchors. A **successful provider terminal event** also delimits the final record; a dropped connection does not. This EOF rule was added after the first real Codex exchange omitted its final LF.

```text
{"type":"margin","quote":"A real passage.","kind":"question","text":"What assumption makes this true?"}
```

Other headers:

```json
{"type":"quiet"}
{"type":"reply","threadID":"existing-thread","text":"A reply."}
{"type":"sources","sources":[{"title":"A source","url":"https://example.org/"}]}
```

A request with no typed text but a page picture (`RequestInput.isInkOnly`: handwriting) has nothing to quote. It gets its own standing instructions, and its margin headers name a rectangle in 0–1 coordinates of that picture instead (clamped inside it); a quote, or a region beside typed text, is refused. A reply to one of its margin notes goes in that thread (`reply` on the thread the request names):

```json
{"type":"margin","region":{"x":0.1,"y":0.2,"width":0.3,"height":0.1},"kind":"question","text":"What joins these boxes?"}
```

**There is no picture item.** A model that draws anyway is passed over: a `picture` header, `<svg>…</svg>` (closed or not), an XML declaration and the fences round them are dropped without an error and without a second call, so the answer is its words, or nothing.

`ResponsePlan.additions` is the last boundary before the host writes: it resolves quotes, places regions within the `pageRegion` the picture showed, drops unknown threads and applies the read-along cap.

`quiet` must be alone. Margin kinds: question/explanation/flag, at most 60 words; replies at most 150 unless the request explicitly asks for more than 150. Sources require Web and real HTTPS URLs without userinfo. Stream cap 256 KiB/32 items. A malformed item ends the pass and preserves only completed valid items. `ItemStreamParser.finish(emit:)` is mandatory after successful provider completion to flush an EOF-delimited final item; `finish()` alone only validates already delimited input.

For immediate **text previews**, put `type`, `quote`/`threadID`, and `kind` before `text`, as above. The parser exposes only a valid routing prefix plus decoded partial text; previews are cleared before the complete validated item or at cancellation/failure. Other field orders remain valid, but wait until complete.

## Ink

A host that can draw passes `InkSupport` with a pass (API-CHANGES, "The drawing language"): the core's one prompt, its builder of the user message and a reader factory. There is no schema: the model answers in the lines of the core's drawing language. This package never sees strokes or links the core.

- **Sketch** goes straight to `ModelSettings.ink` (the answering model unless another is named) with the prompt as its instructions; no gate, no Web, and no picture unless it marks handwriting. The user message is what `InkSupport.queryBuilder` makes of the title, the note, the passage, the user's words and `RequestInput.earlier` (the drawing this one changes). The answer's bytes go to the reader as they arrive and its events come out as `.ink`: `say` a stage's caption, `drawn` one element, `room` the height under the text, `done`, `refused`. `.writing` begins with the first `say` or `drawn`.
- **No drawing, answer in words:** a refused drawing (including the model's own `NONE`), and the same pass goes on to an explain ask on the answer model, told to use words only (no drawing made of characters). No repair call, no second try. A provider error is still a failure.
- **Over handwriting:** with `RequestInput.clusters` set, `pagePNG` (the app's tagged crop, the only picture sent) goes with the message the host's builder makes. A refused one is answered in words about the handwriting. It goes to the model as an image.
- **A brief, not an item:** an Ask or reply is told in one sentence that it may answer with `{"type":"sketch","about":"…"}` (a `frame` key, once offered, is ignored; any other key drops the brief). The ink model is asked one line, `Draw: <about>` (512 characters at most), with the passage, in the same pass; nothing of the request's own instruction goes with it. The text model never sees the ink prompt. If the brief was all the answer held and nothing is drawn, it is asked again in words.
- **Stalls** (`InkDeadlines`: hedge 10 s, first byte 20 s, stall 12 s, 2 attempts; a model that thinks first is slower to its first byte). With no byte, a route that runs asks side by side starts a second request after `hedge` and takes whichever writes first; a serial route cancels after `firstByte` and asks again. Nothing `firstByte` after the last attempt began: words. Silence for `stall` after the first byte is asked again, since nothing says a drawing is whole before its stream ends. Every re-attempt after a stall is preceded by `InkEvent.Kind.restart`; with no attempt left it is `.refused`. The extra request goes to the same model. Claude Code has its own limits: no hedge, first byte 90 s, stall 60 s, one attempt, since a second process would spend the plan twice. It is allowed only by a budget that has room with every request in flight counted, or a confirmed one. A cancelled or failed pass ends its sketch at once. Only the sketch's own stream is cancelled, so words being written beside it go on. A provider error is not retried.
- **A pause** whose gate says `picture` is a Sketch of the changed passage.
- **What a host may show:** `.sketchBrief` (what will be drawn), `say` (a stage's caption), `.hedging` (a backup request is running), `.restart` (the first try stalled: drop strokes and captions), then strokes. Each is said only when true; an Ask's sketch may still be dropped (budget, route), so clear the wait at `.finished`.
- **`prepareSketch()`** starts the ink model's process when a sketch looks likely, and an Ask or reply with ink support starts it as it begins. Nothing else keeps one.
- **Effort:** reading along, answering and drawing each have their own level (`ModelSettings`: off, low and low unless chosen). A model that lacks it is given the next above, else its highest (`ProviderModel.level(for:)`); Claude Code takes nothing under `low`.

## Routes

Two routes, and `CompanionRouter` picks by the model's ID: `claude-code/…` goes to the Claude Code CLI, any other to pi-ai. Neither has web search.

- **Claude Code:** `ClaudeCodeProvider` runs the person's own `claude` (2.1.259 or later), signed in to and paid for in their terminal; Syncr reads no credential of it. One process answers one request: no tools, MCP servers, hooks, CLAUDE.md files or saved session, in a temporary folder removed afterwards. It cannot list models, so Opus, Sonnet, Haiku and Fable are offered by alias.
- **pi-ai sign-in:** any provider `@earendil-works/pi-ai` supports, by its own sign-in or an API key (`PiAI.swift`, `PiAIHelper.swift`, and the Node helper in [`../companion-helper`](../companion-helper), run as `node main.ts` with no build step; `npm ci` there first). One helper per app, started at the first use and retired after 300 s idle; it ends when its input closes, so a crashed app leaves nothing running. Node is looked for on the app's `PATH`, in Homebrew's folders and `~/.local/bin`, then on the login shell's `PATH` (`ChildProcess.searchPath`), 22.19 or later; older or missing is the route's state. Its environment is an allow list (`PATH`, `HOME`, `USER`, `TMPDIR`, `LANG`), and only a provider with a stored credential is ever asked or listed, so no stray key or cloud login pays for anything. **Credentials never touch the helper's disk:** pi-ai's `CredentialStore` asks Swift over the pipe, and `PiAIKeychain` keeps them as device-only generic passwords (service `dev.syncr.companion.pi`, account = provider ID). Syncr never reads pi's `~/.pi`. Claude and OpenAI keys saved by an earlier build are moved here once (`adoptOldKeys`). A model ID is `provider/model`, and only models that take pictures are listed, since handwriting is sent as one. The system prompt goes first and unchanged, with a `sessionId` made from it for the providers' prompt caches and no server-side conversation. No tools and no Web. Asks run side by side; a cancel not answered in 2 s, or a pass of 180 s, ends it (killing the helper's process group if need be). One JSON object per line each way: `hello`/`ready`, `ask`/`text`/`usage`/`done`/`failed` (reasons `signed_out`, `limit`, `refused`, `cut_off`, `outdated`, `other`), `cancel`, `models`, `login`/`logout`/`login_answer` with `auth_url`, `device_code`, `login_prompt`, `login_prompt_done`, `login_info`, `login_done`, `login_failed`, and `cred_read`/`cred_list`/`cred_modify`/`cred_delete` answered by `cred_value`/`cred_ok`. **Not yet run against a real provider.** Each provider's terms decide whether its plan may be used from another app.
- **Linked agent:** `LinkedAgentProvider(link:note:)` offers each request of a note to the agent linked for it and yields its whole answer as one `.text`; it knows nothing of sockets. `AgentLink` is the meeting point: the host's endpoint calls `attach`, `wait` (takes the next request), `answer` (judged first by the engine that asked, `StreamRequest.check`: its own parser or drawing reader over the whole text, so a refusal says why and the agent sends it again; the second refusal ends the request, and the person is told that no answer came), `detach` and `close`. Agents are held by reach: `attach(connection:name:note:)` with a note's id, or nil for every note. A request goes to its note's agent, else to the one for every note; the queue, the waits, `away`, `expect(_:note:)`, `isAwaited(note:)`, `linkedName(note:)` and "Another agent took over" are each a reach's own. One connection may hold several reaches, and `wait(connection:note:)` names which it waits in. `detach` fails only that connection's requests, and hands one that another agent covers to that agent. `leave(connection:note:)` ends a connection's waits for a note it no longer works in. `attach(…, once: true)` is a `start`'s: it holds the note only until its request is over, and `release` drops it when none came. An agent that waits again with a request unanswered is given it once more: its reply was lost, or its helper was started again. A gate request is answered quiet on the spot and never sent. A note no one covers fails at once with "No agent is linked to this note. In Claude Code, run /syncr:link."; one that is linked and does not take the request in 20 s (two minutes while it is still on an earlier one) fails with its name; one taken and not answered in 5 minutes fails too. Stop withdraws the request, and a late answer is told it was cancelled. `inkDeadlines` for this route has no hedge and no limit under the 5 minutes, since an agent answers whole. Usage is reported as zero tokens, so the agent's use never counts against the day's budget.
- **Recorded:** `RecordedStreamProvider` replays credential-free deltas, delays, usage and injected failures.

## Gate, settings, budget and local evidence

When Syncr may speak by itself is `PauseRule.due` (`Trigger.swift`), which the host asks; its cases are in `code/shared/companion/pause-v1.json`. A `?` still for 2.5 s or an `=` for 6 s opens an answer; 12 new strokes or 40 letters with neither leave a noticed line after 30 s, twice as long after each read that had nothing to say, up to 4 minutes. Never while the pen or keys go, within 20 s of a read, with a noticed line unopened or with the day's share used. `TriggerMachine` holds the floor under it: Thinks with you, changed note, 2.5 seconds idle, 20 seconds since the previous pass, no pass in flight, fewer than three undismissed/unpinned notes and budget remaining. Gate input has a bounded changed passage, nearby text, Tell and reader, and one picture of new handwriting (`writingPNG`, at most 768 px); no other images and no Web. A strict small JSON decision (`decision:quiet|speak`, one-line `reason`, `kind:question|explanation|picture`) is logged locally. Only speak can launch the answer model, and a `picture` kind is a sketch when the host passed ink support, else an explanation; a gate that exhausts the budget cannot silently launch it. Explicit asks bypass the gate; Off gates before provider work and a budget override needs host confirmation. What Syncr begins by itself may spend at most half of either of the day's limits, checked before each of its requests; `BudgetMeter.unlimited` ends the limits and the half.

`ModelSettings.defaults(from:)` picks only IDs the provider actually lists. Lowest positive input+output catalog cost is the gate proxy where available; otherwise hydrogen/nano/haiku/spark/luna/mini/terra family preference. Answers prefer current Neon/Carbon/Sol/Pro/Astra/Sonnet families, numerically newest within family. Opus, Fable and Mythos are never a default; they are used only when the person picks one. Catalogs do not expose a universal size/quality order: this is a documented heuristic, not a measured strength claim. This machine selected **GPT-6 Luna / GPT-6.1 Sol**. Users can select both independently. Hosts take their defaults from this catalog selector.

Usage records roll over by local day, retain cache categories and fall back to request counting when unreported. An interrupted unmetered request is charged as unmetered; host persists the meter. `LocalDecisionLog(stateFolder:)` appends `companion-decisions.jsonl` (0600): time, event, passage; gate/model/seconds; feedback has action dismiss and itemID. At 1 MiB it is renamed `companion-decisions.1.jsonl`, replacing the one before. These are app-state files, never note contents. Hosts call `recordFeedback` for explicit user actions.

## Speed

`SYNCR_COMPANION_TRACE=<file>` makes the engine append one line per pass with the time of each stage from ask to first text (see API-CHANGES, "Speed round"). It records numbers only. A sketch also records `ink_retry` (extra attempts), `ink_stall` (`first_byte` or `mid`) and `ink_hedged` (1 when the second request won), each only when it happened. `TraceSink.note(purpose:ms:facts:)` adds a host's own line to the same file, such as when the pen finished.

`swift run SyncrCompanionReplay [--runs N] [--gaps 0,2] [--cold S] [--provider-scale X] [--only ask-text|read-text] [--json out.json]` runs the real engine and the real pi-ai transport against a fake helper that replays recorded answers (`Sources/SyncrCompanionReplay/Fixtures`). Provider time is recorded, so it can be subtracted: `engine = total - provider`. With the default `--provider-scale 0` the provider answers at once and the total is the engine's own time, including a modelled helper start-up (`--cold`, measured from the real helper). Conditions: `cold` (first ask), `warm` (second ask), `after-cancel` (typing cancelled a pass); `--gaps` is the pause between typing and asking. Chunking and pace after the first token are synthetic; first-token and gate times and the answer text are recorded.

`SYNCR_COMPANION_TRACE=<trace> swift run SyncrCompanionReplay --asks --ledger <ledger> --max-calls N` is the live latency sheet: the 8 ask and explain cases of `Judgment/` through the engine, one call each, then a table per kind and the thinking level in effect. The ledger's lines never pass N and the trace is kept. Add `--fake` to run it against the fake pi, with no call. It uses the providers connected in the Mac app and Claude Code (`--model` and `--ink-model` take `provider/model` or `claude-code/<alias>`); `--model <id>` replaces the answer model and `--only` picks cases by kind or id (`draw`, or `e07,s06`). The ledger counts provider requests, so a sketch that falls back to words is two.

With `--reader <exe>` the draw cases (4 in the judgment set) run as Sketch passes and the asks may end with a brief; each item and the core's verdict on it are printed. The reader is the core's, as a process, so this package stays free of the core: `cargo build --release --example ink_read` in `code/core`, then `--reader <repo>/code/core/target/release/examples/ink_read`. `--ink-model <id>` replaces the ink model; `--ink-only` skips the words that follow a refused sketch; `--as-ask` sends the draw cases as ordinary asks, to see whether the answer asks for a drawing.

## Judgment

`Judgment/{student,engineering,journal}.json` contains 24 authored plausible excerpts: 12 quiet, 4 ask, 4 explain, 4 draw (answered in words until ink: scored as explanations), with exact ground-truth passage and Tell. The owner must add the real-use half later; no private library was accessed.

Authored cases and `recorded.json` are versioned. Generated results and raw RPC traces under `Judgment/Results/` are ignored: they can contain prompts, provider output, timings, and machine-specific metadata. Historical live results mentioned below are local evidence, not files supplied by a clone. The sanitized EOF-framing regression fixture remains versioned under the checks target.

```sh
# Offline functional run; no credentials or inference (use a fresh output filename each run):
swift run SyncrJudge --output Judgment/Results/recorded-functional.json
# Actual inference, opt-in, ledgered in Judgment/Results/live-calls.jsonl, maximum 60 engine J1 calls total:
swift run SyncrJudge --route live --live-manual --output Judgment/Results/local-baseline.json
# Optional --gate-model ID --answer-model ID.
# Replay a locally generated baseline without inference:
swift run SyncrJudge --replay Judgment/Results/local-baseline.json
```

The runner and scorer (`SyncrJudgment`, a target the app does not link) always gate every case and answer only speak. It reports numerator/denominator for expected quiet, expected speech, correct kind, correct passage; missed speech/errors count against kind/passage. A precise subquote is correct if its resolved UTF-8 span lies within the marked passage. All emitted quotes must satisfy that condition. It writes dated raw responses, errors, usage, timings, settings and measures, refusing to overwrite results. `recorded.json` is a hand-scripted functional fixture, not a quality baseline. Scorer checks inject a false alarm.

Live baseline on 2026-11-16: 24 gates + 11 answers = 35 Codex calls. Quiet 12/12; spoke 11/12; kind 7/12; passage 9/12 after offline containment rescore (original exact-equality scorer was 6/12). Five generated pictures remain uninspected. Preserve both original and rescored results; replay timings are not live timings. No subject-quality or on-screen claim follows from these numbers.

Live E1 smoke: two calls total, no more planned. First uncovered missing final LF; sanitized real exchange is replayed by checks after the parser fix. Second measured first token **3.538s**, first complete item **4.046s**: it did **not** meet the 3s target. Baseline answer first-token median **2.690s** (range 2.055–8.818); first complete item median **5.527s** (3.133–8.828). Gate median **1.872s** (1.523–5.384), not uniformly under 2s. No live key-route or first-picture-step timing here. No P2 tuning calls. All 37 engine calls were recorded in a local ledger that is not in the repository.

## What checks cover / do not cover

Recorded checks: anchors/ink regions/write plan/readers/triggers/budgets; 600s Off = zero attempts; arbitrary incremental framing and EOF; provisional text; the pi-ai helper protocol against a fake helper; the Claude Code route against a fake `claude`; simulated hour = 180 gates/60 speak-only answers; cap/budget/invalid gate; drawing anyway gives words or nothing; scorer and local feedback.

Not verified here: live providers, screenshot quality, Mac UI/ink/storage cancellation, uniform latency targets, image seen/relaunch/sync, or phone behavior. Those are host/core rounds. No device command, real library read, migration, generated-binding edit or new dependency was used by this agent.
