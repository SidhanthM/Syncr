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

`SyncrCompanionChecks` is a registry of named checks (`SyncrCheckKit`, which the Mac's checks use too): it runs them all and prints one `FAILED <name>: <reason>` line for each that failed. `--list` shows the names, `--only <pattern>` runs the check of that name, else every check whose name contains it, and `--codex-idle` or `--antigravity` runs that group.

## One engine per open note

`CompanionEngine` is an actor. Supply a provider, separate gate/answer/ink `ModelSettings`, an app-state folder and a budget. `events(for:at:confirmedBudget:ink:)` accepts `.ask(RequestInput)`, `.reply(RequestInput)`, `.pause(RequestInput)` or `.sketch(RequestInput)` and returns an `AsyncStream<EngineOutput>`. All note text, selection/changed UTF-8 byte spans, threads, Tell, reader and images arrive as plain values. All proposed additions leave as plain values. There is no note-write path in this package.

- At most one pass; a concurrent explicit ask fails clearly. Ineligible pauses produce an empty stream without constructing a request or launching transport.
- Output includes first-token timing, provisional margin/reply text, validated complete items, gate decisions and separately categorized token usage.
- **Host transaction rule:** show complete `.item`s immediately, but stage their writes until `.finished`. On `.failed`, the complete validated prefix may be committed; on `.cancelled`, discard the entire pass's staged additions. This preserves the cancellation requirement that the note is unchanged apart from the user's typing. Never store `.textPreview`; a nil one clears the preview. Recheck note identity/mode/generation at the host boundary. An engine cannot undo writes a host prematurely committed.
- Call `activity(at:)` for typing/ink changes (conservatively cancels the current pass); use `idleActivity(at:)` for movement without changes. Cancel/close on note switch, Off or shutdown. The engine never invokes MainActor. Do not await it, snapshot images, or perform disk/network work on the pen's path.
- `lastRequest` is the actual selected route's body/commands without authentication, with images represented by MIME, byte size and SHA-256 instead of bytes. Request objects retain image bytes only to send them.
- Cache order: standing instructions, unchanged note, changed passage and dynamic metadata/images. Claude marks the standing instructions and unchanged note with explicit ephemeral cache breakpoints; other routes retain the same stable prefix. `Usage` separates uncached input, output, cache reads and writes (OpenAI's cached input is subtracted from its input total).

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

A request with no typed text but a page picture (`RequestInput.isInkOnly`: handwriting) has nothing to quote. It gets its own standing instructions, and its margin headers name a rectangle in 0–1 coordinates of that picture instead (clamped inside it); a quote, or a region beside typed text, is refused:

```json
{"type":"margin","region":{"x":0.1,"y":0.2,"width":0.3,"height":0.1},"kind":"question","text":"What joins these boxes?"}
```

**There is no picture item.** A model that draws anyway is passed over: a `picture` header, `<svg>…</svg>` (closed or not), an XML declaration and the fences round them are dropped without an error and without a second call, so the answer is its words, or nothing.

`ResponsePlan.additions` is the last boundary before the host writes: it resolves quotes, places regions within the `pageRegion` the picture showed, drops unknown threads and applies the read-along cap.

`quiet` must be alone. Margin kinds: question/explanation/flag, at most 60 words; replies at most 150 unless the request explicitly asks for more than 150. Sources require Web and real HTTPS URLs without userinfo. Stream cap 256 KiB/32 items. A malformed item ends the pass and preserves only completed valid items. `ItemStreamParser.finish(emit:)` is mandatory after successful provider completion to flush an EOF-delimited final item; `finish()` alone only validates already delimited input.

For immediate **text previews**, put `type`, `quote`/`threadID`, and `kind` before `text`, as above. The parser exposes only a valid routing prefix plus decoded partial text; previews are cleared before the complete validated item or at cancellation/failure. Other field orders remain valid, but wait until complete.

## Ink

A host that can draw passes `InkSupport` with a pass (API-CHANGES, "Ink"): the core's frozen prompt and schema, and a reader factory. This package never sees strokes or links the core.

- **Sketch** goes straight to `ModelSettings.ink` with the frozen prompt as its instructions; no gate, no Web, and no picture unless it marks handwriting. The user message is the host's `InkSupport.queryBuilder` (the core's), or without one only the passage and its paragraph. The answer's bytes go to the reader as they arrive and its events come out as `.ink`.
- **No drawing, answer in words:** a refused item (including the model's own "answer in words"), or a route that may not draw (native Codex), and the same pass goes on to an explain ask on the answer model, told to use words only (no drawing made of characters). No repair call, no second try. A provider error is still a failure.
- **Over handwriting:** with `RequestInput.clusters` set, `pagePNG` (the app's tagged crop, the only picture sent) goes with the line `Tagged clusters: m1, m2` and any selected passage. A refused one is answered in words about the handwriting. On Antigravity this is the `agy acp` path below; on the key routes, an image part.
- **A brief, not an item:** an Ask or reply is told in two sentences that it may answer with `{"type":"sketch","about":"…"}`, with an optional `"frame"` of `graph`, `grid`, `axes` or `freehand` (any other value is dropped, any other key drops the brief). The ink model is asked one line, `Draw: <about>` (512 characters at most), with the passage, in the same pass; nothing of the request's own instruction goes with it. The text model never sees the ink prompt. If the brief was all the answer held and nothing is drawn, it is asked again in words.
- **Stalls** (`InkDeadlines`: hedge 6 s, first byte 12 s, stall 12 s, 2 attempts). With no byte, a route that runs asks side by side starts a second request after `hedge` and takes whichever writes first; a serial route cancels after `firstByte` and asks again. Nothing `firstByte` after the last attempt began: words. Silence for `stall` after the first byte is asked again. Every re-attempt after a stall is preceded by `InkEvent.Kind.restart`; with no attempt left it is `.refused`. A finished item whose stream stays open is kept. The extra request goes to the gate model when it differs and may carry ink. An extra request is allowed only by a budget that has room with every request in flight counted, or a confirmed one. A cancelled or failed pass ends its sketch at once. Only the sketch's own stream is cancelled, so words being written beside it go on. A provider error is not retried.
- **A pause** whose gate says `picture` is a Sketch of the changed passage.
- **What a host may show:** `.sketchBrief` (what will be drawn), `.header` (what it is so far), `.hedging` (a backup request is running), `.restart` (the first try stalled: drop strokes and header), then strokes. Each is said only when true; an Ask's sketch may still be dropped (budget, route), so clear the wait at `.finished`.
- **`prepareSketch()`** starts the ink model's process when a sketch looks likely, and an Ask or reply with ink support starts it as it begins. Nothing else keeps one: on Antigravity no spare follows a sketch (unless that model also gates or answers).
- **Effort and constraint, by route:** pi `off` (pi raises it to the model's lowest), unconstrained. Antigravity `low`, unconstrained (it has no constrained output). OpenAI key: schema in `text.format`, strict, the prompt as a leading `developer` message. Claude key: `output_config.format`, with `minItems`/`maxItems` cut from the text, wherever they sit. The schema is spliced into the body as the host's bytes (`SchemaSplice`), so its property order reaches the model. Both key routes are told an effort by purpose (`Effort.swift`): the lowest the model allows for the gate and ink, thinking off where Claude allows it, and `low` for words; a model not in that table is told nothing. A Claude refusal or cut-off answer is named as such, and a paused Web search is continued, at most five times. Neither has been run live.

## Routes

- **Claude key:** `ClaudeKeychain` generic password service `dev.syncr.companion.claude`, account `api-key`, device-only storage. Native Messages SSE (`stream:true`, `anthropic-version:2026-10-21`), text deltas, cumulative usage and cache breakpoints. Paginated `/v1/models`; Web uses the server search tool. `HTTPTransport.stream` is injectable; `URLSessionTransport` uses ephemeral URLSession bytes and cancels its session with the stream.
- **OpenAI key:** `OpenAIKeychain`, service `dev.syncr.companion.openai`, same account/storage policy. Responses SSE, `response.output_text.delta` and `response.completed`, `store:false`, image content blocks, usage/cache accounting and optional Web search. Catalog from `/v1/models`. Keys are never shown in previews/logs.
- **Codex sign-in:** pi owns OAuth; Syncr never reads or copies its credentials. Use `pi /login` then `pi auth check --provider openai-codex`. The route keeps one isolated RPC child per provider/engine. Each pass waits for `new_session`, `set_model`, disabled retry/compaction and low thinking, then sends its complete prompt. `message_update.assistantMessageEvent.text_delta` is forwarded immediately; `message_end` supplies usage; only `agent_settled` completes the provider pass. `clear_queue` + `abort` are sent on cancellation, and the child is terminated to unblock stalls. Errors/death/cancellation restart on the next pass; normal passes reuse the child with no history. After five minutes without a pass, a one-shot idle retirement releases the child, pipes and temporary cwd; the per-note engine and semantic state remain, and the next pass starts a fresh child lazily. Request admission invalidates retirement under the ownership lock; timer generation and child identity checks reject stale callbacks. This internal timeout keeps gate/answer bursts warm without retaining a subprocess indefinitely for every idle tab. Closing stdin requests clean shutdown; owned children are reaped. No tools, extensions, MCP, skills, templates, themes or repository-context discovery; ephemeral temp cwd, no saved sessions and offline startup. Optional sanitized `trace` records protocol structure/deltas, not prompts/images/credentials.
- **Antigravity sign-in:** the official `agy` tool in headless stream-json mode; `agy` owns sign-in and Syncr reads no credential (`Antigravity.swift`; checked with agy 1.5.26). Each child gets its own temporary data folder (`--gemini_dir`, mode 0700), so no conversation, log or project reaches the owner's `~/.gemini`; the folder is removed, after the process is dead, before the pass ends. A folder left by a crashed app is swept at the next launch, and children still running at quit are discarded on exit. The folder holds the agent (`excludeDefaultComponents`, no tools: about 450 input tokens before our words, against 10,305), strict permissions with deny rules, and a hook that denies every tool; the one task tool `agy` still gives the model is denied by it. Nothing is sent unless `init` reports that agent and `strict`. A pass may then see only `step_update` (`user_input`, `agent_response`, `error_message`), `result`, and the same `init` again; any other event or step ends it. A timeout or cancel kills the child's whole process group, so a helper holding its output cannot keep the pass open (the pi route does the same). `agy` cannot reset a conversation, so a child serves one pass; the next is started ahead for each model in use (`warmUp(model:)`, about 200 MB each) and retired after 300 s idle; a pass times out at 180 s. `--effort low` on every call; `models()` is `agy models` with the level cut off each id. **Pictures** go through `agy acp`, since stream-json takes text only: any request carrying one (handwriting, a stored image, or the page picture of a note with ink). The same folder, agent, hook and rules, `--disable-telemetry`, one child per pass with the next started ahead once a picture has been asked about (so the first is about a second slower). ACP does not say which agent it took and falls back to the coding agent silently, so nothing is sent unless the child's log shows a custom agent (`agentScript=true`) and no fallback; model and `low` are set per session and read back (its default is `high`); a permission request is refused and ends the pass. The only other thing it may send unasked, before the prompt or after, is a `session/update` of kind `agent_message_chunk`, `agent_thought_chunk`, `available_commands_update`, `config_option_update`, `session_info_update` or `usage_update`; a `tool_call`, any other method or kind, a malformed update or an unasked-for response ends the pass. ACP also asks a model for a conversation title, so **a picture pass costs two requests**, the second carrying the user's words; no switch for it was found. **No Web.** `--gemini_dir` is not in `agy --help`: if a later `agy` drops it the child will not start, and nothing is written elsewhere.
- **Codex Web fallback / pi absent:** preserves the existing native Codex CLI route (no ink; no retry setting, which codex-cli 0.161.0 refuses for its built-in provider), with isolated ephemeral cwd, read-only sandbox, ignored user config/rules, local tools/plugins/MCP/hooks/agents disabled and native Web enabled only by the switch. It consumes its JSON event records and forwards monotonic agent-message updates/completions. This is **item-level fallback streaming**, not a persistent pi process or guaranteed token deltas. Cancellation terminates only that owned child. Recorded protocol verified; no live Web request made here.
- **pi-ai sign-in:** any provider `@earendil-works/pi-ai` supports, by its own sign-in or an API key (`PiAI.swift`, `PiAIHelper.swift`, and the Node helper in [`../companion-helper`](../companion-helper), run as `node main.ts` with no build step; `npm ci` there first). One helper per app, started at the first use and retired after 300 s idle; it ends when its input closes, so a crashed app leaves nothing running. Node is the login shell's, Homebrew's or `~/.local/bin`'s, 22.19 or later; older or missing is the route's state. Its environment is an allow list (`PATH`, `HOME`, `USER`, `TMPDIR`, `LANG`), and only a provider with a stored credential is ever asked or listed, so no stray key or cloud login pays for anything. **Credentials never touch the helper's disk:** pi-ai's `CredentialStore` asks Swift over the pipe, and `PiAIKeychain` keeps them as device-only generic passwords (service `dev.syncr.companion.pi`, account = provider ID). Syncr never reads pi's `~/.pi`. A model ID is `provider/model`, and only models that take pictures are listed, since handwriting is sent as one. Effort is the least the model takes for the gate and ink, `low` for words. The system prompt goes first and unchanged, with a `sessionId` made from it for the providers' prompt caches and no server-side conversation. Ink goes unconstrained, as on the pi route, unless `SYNCR_PI_STRICT=1`: then an ink `ask` also carries `schema` (the host's JSON Schema object, its bytes on one line), which the helper puts in the provider's own request field; `failed` with reason `other` and detail `schema` is asked once more without it, and both asks are metered. No tools and no Web. Asks run side by side; a cancel not answered in 2 s, or a pass of 180 s, ends it (killing the helper's process group if need be). One JSON object per line each way: `hello`/`ready`, `ask` (optional `schema`)/`text`/`usage`/`done`/`failed` (reasons `signed_out`, `limit`, `refused`, `cut_off`, `outdated`, `other`; detail `schema` with `other` when the schema was not taken), `cancel`, `models`, `login`/`logout`/`login_answer` with `auth_url`, `device_code`, `login_prompt`, `login_prompt_done`, `login_info`, `login_done`, `login_failed`, and `cred_read`/`cred_list`/`cred_modify`/`cred_delete` answered by `cred_value`/`cred_ok`. **Not yet run against a real provider.** Each provider's terms decide whether its plan may be used from another app.
- **Recorded:** `RecordedStreamProvider` replays credential-free deltas, delays, usage and injected failures.

The gate's output cap on the two key routes is 4096 (`StreamRequest.gateOutputCap`): it counts thinking, which some models cannot turn off.

SSE decoding accepts CRLF, multiline data, comments/pings and unknown events, but rejects malformed JSON, errors, truncation, incomplete turns and oversized responses. No provider text or error metadata is interpreted as a file action.

Official references (consulted on 2026-11-16; downloaded copies under `Reference/` are local-only and ignored):
- https://platform.claude.com/docs/en/build-with-claude/streaming.md
- https://platform.claude.com/docs/en/build-with-claude/prompt-caching.md
- https://developers.openai.com/api/docs/guides/streaming-responses
- OpenAI Responses creation/stream-event/prompt-caching API references (official web search).
- Installed pi 1.5.0 `docs/rpc.md`, `rpc-commands.md`, `pi --help`, auth readiness and catalog, plus the sanitized regression exchange in `Sources/SyncrCompanionChecks/Fixtures/codex-smoke-rpc.jsonl`. Raw smoke traces under `Judgment/Results/` stay local.

## Gate, settings, budget and local evidence

Pause eligibility reuses `TriggerMachine`: Thinks with you, changed note, 3 seconds idle, 20 seconds since the previous pass, no pass in flight, fewer than three undismissed/unpinned notes and budget remaining. Gate input has a bounded changed passage, nearby text, Tell and reader; no images or Web. A strict small JSON decision (`decision:quiet|speak`, one-line `reason`, `kind:question|explanation|picture`) is logged locally. Only speak can launch the answer model, and a `picture` kind is a sketch when the host passed ink support, else an explanation; a gate that exhausts the budget cannot silently launch it. Explicit asks bypass the gate; Off gates before provider work and a budget override needs host confirmation.

`ModelSettings.defaults(from:)` picks only IDs the provider actually lists. Lowest positive input+output catalog cost is the gate proxy where available; otherwise hydrogen/nano/haiku/spark/luna/mini/terra family preference. Answers prefer current Neon/Carbon/Sol/Pro/Astra/Sonnet families, numerically newest within family. Opus, Fable and Mythos are never a default; they are used only when the person picks one. Catalogs do not expose a universal size/quality order: this is a documented heuristic, not a measured strength claim. This machine selected **GPT-6 Luna / GPT-6.1 Sol**. Users can select both independently. Hosts take their defaults from this catalog selector.

Usage records roll over by local day, retain cache categories and fall back to request counting when unreported. An interrupted unmetered request is charged as unmetered; host persists the meter. `LocalDecisionLog(stateFolder:)` appends `companion-decisions.jsonl` (0600): time, event, passage; gate/model/seconds; feedback has action dismiss/pin/addToNote and itemID. These are app-state files, never note contents. Hosts call `recordFeedback` for explicit user actions.

## Speed

`SYNCR_COMPANION_TRACE=<file>` makes the engine append one line per pass with the time of each stage from ask to first text (see API-CHANGES, "Speed round"). It records numbers only. A sketch also records `ink_retry` (extra attempts), `ink_stall` (`first_byte` or `mid`) and `ink_hedged` (1 when the second request won), each only when it happened. `TraceSink.note(purpose:ms:facts:)` adds a host's own line to the same file, such as when the pen finished.

`swift run SyncrCompanionReplay [--runs N] [--gaps 0,2] [--pi-cold S] [--pi-session S] [--provider-scale X] [--only ask-text|read-text] [--json out.json]` runs the real engine and the real pi transport against a fake `pi` that replays recorded answers (`Sources/SyncrCompanionReplay/Fixtures`). Provider time is recorded, so it can be subtracted: `engine = total - provider`. With the default `--provider-scale 0` the provider answers at once and the total is the engine's own time, including a modelled pi start-up (`--pi-cold`, `--pi-session`, measured from the real `pi` with no model call). Conditions: `cold` (first ask), `warm` (second ask), `after-cancel` (typing cancelled a pass); `--gaps` is the pause between typing and asking. Chunking and pace after the first token are synthetic; first-token and gate times and the answer text are recorded.

`SYNCR_COMPANION_TRACE=<trace> swift run SyncrCompanionReplay --asks --ledger <ledger> --max-calls N` is the live latency sheet: the 8 ask and explain cases of `Judgment/` through the engine, one call each, then a table per kind and the thinking level pi reports in effect. The ledger's lines never pass N and the trace is kept. Add `--fake` to run it against the fake pi, with no call. `--route antigravity` runs the same sheet through `agy` (`--fake`: a fake agy), `--route pi-ai` through the providers signed in to in the Mac app (`--model` and `--ink-model` take `provider/model`; `--fake`: pi-ai's fake provider), `--model <id>` replaces the answer model and `--only` picks cases by kind or id (`draw`, or `e07,s06`). The ledger counts provider requests, so a sketch that falls back to words is two.

With `--reader <exe>` the draw cases (4 in the judgment set, and in `Judgment/frames/` 2 that want a plot, 2 a table or sequence and 8 a freehand drawing) run as Sketch passes and the asks may end with a brief; each item and the core's verdict on it are printed. The reader is the core's, as a process, so this package stays free of the core: `cargo build --release --example ink_read` in `code/core`, then `--reader <repo>/code/core/target/release/examples/ink_read`. `--ink-model <id>` replaces the ink model; `--ink-only` skips the words that follow a refused sketch; `--as-ask` sends the draw cases as ordinary asks, to see whether the answer asks for a drawing.

**Drawing format trial.** Each object of `cases.json` is drawn once by every arm of `arms.json` (both in `tasks/rounds/companion-draw-v2/trial/`, a folder kept outside this repository), on the Antigravity sign-in. From the repository root, after `npm ci` in `code/companion-helper`:

```sh
T=tasks/rounds/companion-draw-v2/trial
swift run --package-path code/companion SyncrCompanionReplay --freehand-trial --arms $T/arms.json --cases $T/cases.json --out $T/out --model gemini-4-carbon --ledger $T/ledger.jsonl --max-calls 120 --sheet
```

It writes `<out>/<arm>/<case>.json` (raw answer, item, times, tokens), `<out>/sheet/sheet.png` and `<out>/report.md`. `--only-arms` and `--only` run a part; the sheet and report still cover everything in `<out>`. No call is made once the ledger holds `--max-calls` lines. `--recorded $T/recorded` replays stored answers instead, with no model call.

## Judgment

`Judgment/{student,engineering,journal}.json` contains 24 authored plausible excerpts: 12 quiet, 4 ask, 4 explain, 4 draw (answered in words until ink: scored as explanations), with exact ground-truth passage and Tell. The owner must add the real-use half later; no private library was accessed.

Authored cases and `recorded.json` are versioned. Generated results and raw RPC traces under `Judgment/Results/` are ignored: they can contain prompts, provider output, timings, and machine-specific metadata. Historical live results mentioned below are local evidence, not files supplied by a clone. The sanitized EOF-framing regression fixture remains versioned under the checks target.

```sh
# Offline functional run; no credentials or inference (use a fresh output filename each run):
swift run SyncrJudge --output Judgment/Results/recorded-functional.json
# Actual inference, opt-in, ledgered in Judgment/Results/live-calls.jsonl, maximum 60 engine J1 calls total:
swift run SyncrJudge --route codex --live-manual --output Judgment/Results/local-baseline.json
# Optional --gate-model ID --answer-model ID, or chosen claude/openai route with its key.
# Replay a locally generated baseline without inference:
swift run SyncrJudge --replay Judgment/Results/local-baseline.json
```

The runner and scorer (`SyncrJudgment`, a target the app does not link) always gate every case and answer only speak. It reports numerator/denominator for expected quiet, expected speech, correct kind, correct passage; missed speech/errors count against kind/passage. A precise subquote is correct if its resolved UTF-8 span lies within the marked passage. All emitted quotes must satisfy that condition. It writes dated raw responses, errors, usage, timings, settings and measures, refusing to overwrite results. `recorded.json` is a hand-scripted functional fixture, not a quality baseline. Scorer checks inject a false alarm.

Live baseline on 2026-11-16: 24 gates + 11 answers = 35 Codex calls. Quiet 12/12; spoke 11/12; kind 7/12; passage 9/12 after offline containment rescore (original exact-equality scorer was 6/12). Five generated pictures remain uninspected. Preserve both original and rescored results; replay timings are not live timings. No subject-quality or on-screen claim follows from these numbers.

Live E1 smoke: two calls total, no more planned. First uncovered missing final LF; sanitized real exchange is replayed by checks after the parser fix. Second measured first token **3.538s**, first complete item **4.046s**: it did **not** meet the 3s target. Baseline answer first-token median **2.690s** (range 2.055–8.818); first complete item median **5.527s** (3.133–8.828). Gate median **1.872s** (1.523–5.384), not uniformly under 2s. No live key-route or first-picture-step timing here. No P2 tuning calls. All 37 engine calls were recorded in a local ledger that is not in the repository.

## What checks cover / do not cover

Focused idle lifecycle checks: `swift run --package-path code/companion SyncrCompanionChecks --codex-idle` from the repository root. These use only the offline Python RPC fixture with a short injected timeout, including active-request protection, idle reaping, lazy restart, replayed stale timers, cancellation, immediate shutdown and temporary-cwd cleanup. They also run in the full companion checks.

Recorded checks: anchors/ink regions/write plan/readers/triggers/budgets; 600s Off = zero attempts; arbitrary incremental framing and EOF; provisional text; both native SSE routes, truncation/cache accounting; persistent pi reuse/reset/death/restart/abort; native Web fallback/cancellation and blocked-stdin/SIGPIPE regression; simulated hour = 180 gates/60 speak-only answers; cap/budget/invalid gate; drawing anyway gives words or nothing; scorer and local feedback.

Not verified here: live Claude/OpenAI keys, live native Web, screenshot quality, Mac UI/ink/storage cancellation, uniform latency targets, image seen/relaunch/sync, or phone behavior. Those are host/core rounds. No device command, real library read, migration, generated-binding edit or new dependency was used by this agent.
