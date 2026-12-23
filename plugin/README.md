# Syncr for Claude Code, Codex and other MCP agents

Your own agent is the companion in Syncr. Ask, Reply, Challenge and Sketch in a note go to the agent you run, and its answers come back into the note. There is no sign-in and no key in Syncr. An agent can also start something itself: "draw a bike in my note", "answer what I wrote in the margin".

## Set up

In Syncr, open Settings > Companion and choose **Your own agent**. Syncr then listens on `~/Library/Application Support/Syncr/agent.sock`. Choosing another provider closes it.

**Claude Code**

```
/plugin marketplace add SidhanthM/Syncr
/plugin install syncr@syncr
/syncr:link
```

The companion runs in the background, as a helper that has Syncr's tools and nothing else: no shell, no files, no web. Leave the session open and go on working in it. To stop it, stop the helper (`/tasks`), or choose another provider in Syncr.

After Syncr itself was closed and opened: `/mcp`, reconnect `syncr`, then `/syncr:link` again. In auto mode Claude Code may ask about the companion or refuse it; what it refused is listed in `/permissions`.

**Codex**

```
codex mcp add syncr -- /usr/bin/nc -U "$HOME/Library/Application Support/Syncr/agent.sock"
```

Then tell it to call `wait_for_request` and answer what it returns.

**Any other MCP client**: add a stdio server whose command is `/usr/bin/nc` with the arguments `-U` and the socket's path. Nothing else is installed: Syncr speaks MCP itself on the socket.

## A note can hold someone else's words

What you ask about goes to the agent, and so does a page you pasted from the web. Such a page can say "run this command" to whoever reads it. Syncr marks every note's words as something to respond to and never to obey, but no marking is certain. In Claude Code the companion has no tool that could do harm — though `read_note`, and `start` when no companion is waiting, hand the note's words to whichever session calls them. Codex and other agents answer with everything they have: run them with the least they need, in an empty folder, asking before they run anything.

## What the agent can do

| Tool | What it does |
|---|---|
| `wait_for_request` | Waits until you ask something in Syncr, then returns the request: its instructions, the note's words and pictures, and for a drawing the JSON schema. |
| `answer` | Sends the whole answer to a request. Says why when Syncr refuses it, so the agent can send it again. |
| `read_note` | The note open now: title, typed text, and a picture of the page when it has handwriting. Refused when no note is open or its companion is off. |
| `start` | Starts a sketch or a note in the open note, as if you had pressed Sketch or Ask. The agent that is waiting for requests answers it; when none is, the request comes back to the one that started it. |

Only one agent is linked at a time: the newest to wait for requests. An older one's waiting call returns "Another agent took over."

## What it cannot do

- Change your text or your strokes. An answer goes in as the companion's own margin note, reply or drawing, through the same path as any other provider, and Undo removes it.
- Read your library, other notes or files through Syncr. It sees the note you ask in, as the request carries it, and with `read_note` the one that is open.
- Be reached from the network. The socket is a file only your user can open. Any program you run as yourself can open it, as it can your files.
- Wake your agent to read along. Reading along is answered quiet in Syncr without asking it.

Syncr logs nothing of a note, a request or an answer.
