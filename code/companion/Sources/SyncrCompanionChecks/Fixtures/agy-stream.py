#!/usr/bin/env python3
# A stand-in for `agy`'s headless stream-json mode, `acp`, `models` and `usage`. Like the real one it saves the conversation in --gemini_dir.
# Every start and every message is logged beside this script, so checks can see which process and folder saw what.
import json, os, subprocess, sys, time

flags = dict(a.split("=", 1) for a in sys.argv[1:] if a.startswith("--") and "=" in a)
args = sys.argv[1:]
def value(name): return args[args.index(name) + 1]
folder = flags["--gemini_dir"]

if "models" in args:
    print("Fetching available models...")
    for line in ["gemini-4-neon-high\tGemini 4 Neon (High)", "gemini-4-neon-low\tGemini 4 Neon (Low)", "gemini-4-carbon-low\tGemini 4 Carbon (Low)",
                 "gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)", "gemini-pro-orchestrator\tOrchestrator (Carbon)", "claude-opus-5-5-low\tClaude Opus 5.5 (Low)"]:
        print(line)
    sys.exit(0)
if "usage" in args:
    if "signedout" in sys.argv[0]: print("Error: Please sign in to view account usage."); sys.exit(1)
    print('{"status":"SUCCESS"}'); sys.exit(0)

def emit(value, end="\n"):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + end); sys.stdout.flush()
def log(**v):
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "agy-calls.jsonl"), "a") as f:
        f.write(json.dumps({"pid": os.getpid(), "folder": folder, **v}) + "\n")
def helper(content):
    # A grandchild that keeps our output open, as one of agy's own helpers could. "ORPHAN" leaves it behind alone.
    log(ev="helper", helper=subprocess.Popen(["sleep", "8"]).pid)
    if "SIMULATE_HELPER_ORPHAN" in content: os._exit(0)
    time.sleep(30)
def fail(error): emit({"event": "result", "result": {"status": "ERROR", "error": error}}); sys.exit(1)

acp = "acp" in args
model = "acp" if acp else value("--model")
log(ev="spawn", model=model, effort=None if acp else value("--effort"), flags=args)
with open(flags["--log-file"], "w") as f: f.write('I1 x.go:1] Propagating selected model override to backend: label="Fake (Low)"\n')
if model == "noauth": fail("authentication failed or timed out")
settings = json.load(open(folder + "/antigravity-cli/settings.json"))
# The hook must really answer "deny": agy lets a tool through when a user hook breaks.
hook = json.load(open(folder + "/config/hooks.json"))["syncr-deny"]["PreToolUse"][0]
assert hook["matcher"] == "*" and json.loads(subprocess.check_output(["sh", "-c", hook["hooks"][0]["command"]])) == {"decision": "deny"}
agent = value("--agent") if os.path.exists(folder + "/config/agents/" + value("--agent") + ".md") else "default"

def serve_acp():
    options = {"model": "gemini-4-neon", "thought_level": "high", "mode": "default"}
    def reply(i, result): emit({"jsonrpc": "2.0", "id": i, "result": result})
    def update(kind, **v): emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": {"sessionUpdate": kind, **v}}})
    for line in sys.stdin.buffer:
        message = json.loads(line)
        method, i, params = message.get("method"), message.get("id"), message.get("params", {})
        if method == "initialize": reply(i, {"protocolVersion": 1})
        elif method == "session/new":
            # The real one writes this line, and only for a custom agent; a script named "noproof" falls back as it does.
            taken = agent == "syncr" and "noproof" not in sys.argv[0]
            with open(flags["--log-file"], "a") as f:
                if not taken: f.write('I1 x.go:2] Agent "syncr" not found, falling back to default\n')
                f.write("I1 x.go:3] Creating new cascade trajectory (agentScript=%s)\n" % str(taken).lower())
            reply(i, {"sessionId": "s"})
            update("available_commands_update", availableCommands=[])
        elif method == "session/set_config_option":
            # Like the real one, choosing a model leaves the level at high. "stuck" keeps it there.
            if not (params["configId"] == "thought_level" and options["model"] == "stuck"): options[params["configId"]] = params["value"]
            if params["value"] == "nosy": update("current_mode_update", currentModeId="code")
            reply(i, {"configOptions": [{"id": k, "currentValue": v} for k, v in options.items()]})
        elif method == "session/prompt":
            blocks = params["prompt"]
            content = blocks[0]["text"]
            log(ev="message", turns=1, content=content, images=[b["mimeType"] for b in blocks if b["type"] == "image"], options=options)
            with open(folder + "/antigravity-cli/conversation.txt", "a") as f: f.write(content)
            if "SIMULATE_TOOL" in content: update("tool_call", name="manage_task", status="in_progress"); time.sleep(30)
            if "SIMULATE_PERMISSION" in content:
                emit({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {}})
                log(ev="permission", answer=json.loads(sys.stdin.readline()).get("result"))
                time.sleep(30)
            # What a pass must not see. The answer follows each, so a reader that skips it completes.
            if "SIMULATE_METHOD" in content: emit({"jsonrpc": "2.0", "method": "fs/did_change", "params": {}})
            if "SIMULATE_MALFORMED" in content: emit({"jsonrpc": "2.0", "method": "session/update", "params": {"update": "tool_call"}})
            if "SIMULATE_STRAY" in content: emit({"event": "tool_call"})
            if "SIMULATE_HELPER" in content: helper(content)
            if "SIMULATE_QUOTA" in content: emit({"jsonrpc": "2.0", "id": i, "error": {"code": -32000, "message": "5-hour usage limit reached"}}); continue
            text = '{"type":"margin","quote":"cache","kind":"question","text":"When is it invalidated?"}\n'
            update("agent_thought_chunk", content={"type": "text", "text": "thinking"})
            update("session_info_update", title="Fake")
            update("agent_message_chunk", content={"type": "text", "text": text[:18]})
            if "SIMULATE_SLOW" in content: time.sleep(30)
            update("agent_message_chunk", content={"type": "text", "text": text[18:]})
            reply(i, {"stopReason": "end_turn", "usage": {"inputTokens": os.getpid(), "outputTokens": 5, "cachedReadTokens": 2}})
if acp:
    serve_acp(); sys.exit(0)
init = {"event": "init", "init": {"agent": agent, "permission_mode": "loose" if model == "loose" else settings["toolPermission"]}}
emit(init)

def step(kind, **v): emit({"event": "step_update", "step_update": {"step_type": kind, **v}})
turns = 0
for line in sys.stdin.buffer:
    message = json.loads(line)
    assert message["event"] == "user"
    content = message["message"]["content"]
    turns += 1
    log(ev="message", turns=turns, content=content)
    with open(folder + "/antigravity-cli/conversation.txt", "a") as f: f.write(content)
    step("user_input", state="DONE")
    if "SIMULATE_QUOTA" in content: fail("5-hour usage limit reached")
    if "SIMULATE_TOOL" in content: step("tool", state="ACTIVE", tool_name="manage_task"); time.sleep(30)
    # Top-level events a pass must not see (the same init again is harmless). The answer follows each.
    if "SIMULATE_EVENT_TOOL" in content: emit({"event": "tool_call", "tool_call": {"name": "manage_task"}})
    if "SIMULATE_EVENT_PERMISSION" in content: emit({"event": "permission_request"})
    if "SIMULATE_LOOSE_INIT" in content: emit({"event": "init", "init": {"agent": "default", "permission_mode": "loose"}})
    if "SIMULATE_SAME_INIT" in content: emit(init)
    if "SIMULATE_HELPER" in content: helper(content)
    # A failed answer with nothing shown is retried by agy itself.
    step("agent_response", state="ERROR"); step("error_message", state="DONE")
    text = '{"type":"margin","quote":"cache","kind":"question","text":"When is it invalidated?"}\n'
    step("agent_response", state="ACTIVE", text_delta=text[:18])
    if "SIMULATE_DIE" in content: os._exit(3)
    if "SIMULATE_SLOW" in content: time.sleep(30)
    step("agent_response", state="DONE", text_delta=text[18:])
    result = {"event": "result", "result": {"status": "SUCCESS", "usage": {"input_tokens": os.getpid(), "output_tokens": 5, "cache_read_tokens": 2}}}
    if "SIMULATE_NO_LF" in content: emit(result, end=""); sys.exit(0)
    emit(result)
