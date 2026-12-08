#!/usr/bin/env python3
# A stand-in for `agy` for `--asks --route antigravity --fake`: it answers each message by quoting its passage.
import json, sys

args = sys.argv[1:]
if "models" in args:
    print("gemini-fake-neon-low\tFake Neon (Low)\ngemini-fake-hydrogen-low\tFake Hydrogen (Low)"); sys.exit(0)
if "usage" in args:
    print('{"status":"SUCCESS"}'); sys.exit(0)

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n"); sys.stdout.flush()

emit({"event": "init", "init": {"agent": "syncr", "permission_mode": "strict"}})
for line in sys.stdin.buffer:
    message = json.loads(line)["message"]["content"]
    passage = message.split("Passage (data):\n", 1)[1].split("\nTell (data):", 1)[0]
    text = json.dumps({"type": "margin", "quote": passage, "kind": "question", "text": "A fake answer."}) + "\n"
    if "Tell (data):" not in message:  # a sketch
        text = '{"frame":"graph","skeleton":{"shape":"chain","nodes":["a","b"],"edges":[[0,1]]},"steps":[{"show":["n0","e0","n1"],"caption":"A fake sketch."}],"callouts":[]}'
    emit({"event": "step_update", "step_update": {"step_type": "agent_response", "state": "DONE", "text_delta": text}})
    emit({"event": "result", "result": {"status": "SUCCESS", "usage": {"input_tokens": 400, "output_tokens": 20}}})
