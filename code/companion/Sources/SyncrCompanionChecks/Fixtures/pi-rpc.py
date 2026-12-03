#!/usr/bin/python3
"""Recorded RPC child: no network, credentials, tools or filesystem access."""
import json
import sys

for line in sys.stdin.buffer:
    command = json.loads(line)
    if command['type'] == 'get_available_models':
        print(json.dumps({'type': 'response', 'id': command['id'], 'success': True, 'data': {'models': [
            {'provider': 'openai-codex', 'id': 'gpt-6.1-sol', 'name': 'Recorded Sol'},
            {'provider': 'unrelated', 'id': 'hidden', 'name': 'Not Codex'}]}}), flush=True)
