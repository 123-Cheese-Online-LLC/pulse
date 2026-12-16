#!/usr/bin/env python3
"""Register Pulse's bundled MCP server with Codex, Claude Code, and Antigravity if installed."""
import json, pathlib

home = pathlib.Path.home()
mcp_script = str(home / 'Applications/Pulse.app/Contents/Resources/pulse_mcp.py')
configured = []

codex = home / '.codex/config.toml'
if codex.parent.exists():
    text = codex.read_text() if codex.exists() else ''
    if '[mcp_servers.pulse]' not in text:
        block = f'\n[mcp_servers.pulse]\ncommand = "/usr/bin/python3"\nargs = ["{mcp_script}"]\n'
        codex.write_text(text.rstrip() + '\n' + block)
    configured.append('Codex')

claude = home / '.claude.json'
if claude.exists():
    data = json.loads(claude.read_text())
    data.setdefault('mcpServers', {})['pulse'] = {
        'type': 'stdio',
        'command': '/usr/bin/python3',
        'args': [mcp_script],
    }
    claude.write_text(json.dumps(data, indent=2) + '\n')
    configured.append('Claude Code')

agy = home / '.gemini/config/mcp_config.json'
if agy.parent.exists():
    text = agy.read_text().strip() if agy.exists() else ''
    data = json.loads(text) if text else {}
    data.setdefault('mcpServers', {})['pulse'] = {
        'command': '/usr/bin/python3',
        'args': [mcp_script],
    }
    agy.write_text(json.dumps(data, indent=2) + '\n')
    configured.append('Antigravity')

if configured:
    print('Registered Pulse MCP in: ' + ', '.join(configured))
else:
    print('No supported AI agent configs found (~/.codex, ~/.claude.json, ~/.gemini/config).')
