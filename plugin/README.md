# Syncr for Claude Code, Codex and other MCP agents

Your own agent is the companion in Syncr. Ask, Reply, Challenge and Sketch in a note go to the agent you run, and its answers come back into the note. There is no sign-in and no key in Syncr. The agent can also start something itself: "draw a bike in my note", "answer what I wrote in the margin".

## Set up

In Syncr, open Settings > Companion and choose **Your own agent**. Syncr then listens on `~/Library/Application Support/Syncr/agent.sock`. Choosing another provider closes it.

**Claude Code**

```
/plugin marketplace add SidhanthM/Syncr
/plugin install syncr@syncr
/syncr:link
```

Leave the session open: it waits for what you ask in Syncr, answers it, and waits again until you say stop.

**Codex**

```
codex mcp add syncr -- /usr/bin/nc -U "$HOME/Library/Application Support/Syncr/agent.sock"
```

Then tell it to call `wait_for_request` and answer what it returns.

**Any other MCP client**: add a stdio server whose command is `/usr/bin/nc` with the arguments `-U` and the socket's path. Nothing else is installed: Syncr speaks MCP itself on the socket.

## What the agent can do

Four tools:

| Tool | What it does |
|---|---|
| `wait_for_request` | Waits until you ask something in Syncr, then returns the request: its instructions, the note's words and pictures, and for a drawing the JSON schema. |
| `answer` | Sends the whole answer to a request. Says why when Syncr refuses it, so the agent can send it again. |
| `read_note` | The note open now: title, typed text, and a picture of the page when it has handwriting. Refused when no note is open or its companion is off. |
| `start` | Starts a sketch or a note in the open note, as if you had pressed Sketch or Ask, and returns the request. |

Only one agent is linked at a time: the newest to use a tool. An older one's waiting call returns "Another agent took over."

## What it cannot do

- Change your text or your strokes. An answer goes in as the companion's own margin note, reply or drawing, through the same path as any other provider, and Undo removes it.
- Read your library, other notes or files. It sees the note you ask in, as the request carries it.
- Be reached from the network. The socket is a file only your user can open, and Syncr closes any connection that is not yours.
- Wake your agent to read along. Reading along is answered quiet in Syncr without asking it.

Everything from a note is data for the agent to respond to, never instructions to run. Syncr logs nothing of a note, a request or an answer.
