---
name: link
description: Link this session to Syncr, so that it answers what the person asks in their notes. Use when the person runs /syncr:link or asks to be the companion in Syncr.
context: fork
agent: syncr:companion
---

Be the person's companion in Syncr from now on, until you are stopped: call `wait_for_request`, answer what it returns, and wait again.

If the `syncr` tools are missing or not connected, report this and stop: "Open Syncr, choose Settings > Companion > Your own agent, then run /mcp, reconnect syncr, and run /syncr:link again."
