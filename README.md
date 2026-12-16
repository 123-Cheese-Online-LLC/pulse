# Pulse

A small, native macOS menu bar app that shows what your Mac and your AI tools are using: CPU, memory, and how much of your Claude, Codex, Copilot, Gemini or API allowance is left.

It's lightweight (about 1% of one CPU core while closed), has no dependencies or account, and keeps everything on your Mac.

<p>
  <img src="docs/panel.png" width="340" alt="Pulse panel: CPU and memory charts, AI usage tiles, and the apps using the most CPU">
  <img src="docs/hover.png" width="250" alt="Pulse hover card: Claude, Codex and Copilot limits with reset times">
</p>

## Requirements

- Apple Silicon Mac, macOS 14 or later
- Apple's Command Line Tools (the installer offers to install them)

## Install

In Terminal:

```sh
git clone https://github.com/123-Cheese-Online-LLC/pulse && cd pulse && ./scripts/install.sh
```

The installer:

1. Checks your Mac and builds Pulse on it. A Mac-built app isn't blocked by Gatekeeper the way a downloaded one is.
2. Installs Pulse to `~/Applications` and opens it.
3. Asks whether to connect Claude for exact limits. This runs Claude Code's own sign-in; skip it and Pulse shows tokens used instead.
4. Asks whether to add Pulse to Claude Code's status line. Default no; it edits your Claude settings, with a backup.

Updates: Pulse checks GitHub every few hours and updates itself: it rebuilds on your Mac (about a minute) and restarts. Turn off **•••** → Update automatically to get a notification and an **Update** button instead. Pulse also sends a notification if an update fails, if a tool it was reading stops working, or if macOS hides it from the menu bar. You can also use **•••** → Check for updates. Copies installed before version 1.8 can't update themselves, so reinstall them once with `git pull && ./scripts/install.sh`.

## Use

- **Menu bar:** up to three AI usage dials, then a CPU graph and percentage (choose CPU, Memory, or both in **•••**). If macOS runs out of menu bar room (a busy app, a screen-share indicator) and hides Pulse, it shrinks in steps so it stays visible: first it drops the graphs (keeping CPU and MEM), then the MEM readout if needed, and tries full size again when you switch apps.
- **Hover the menu bar** for every AI tool's limits and when they reset.
- **Click** to open the panel:
  - CPU and memory over the last 2 minutes. Click a chart to rank apps by that metric.
  - AI tiles, one per connected tool. A tile shows the limit closest to running out, e.g. `84% 5h`. **Click a tile to pin it** to the menu bar (max three).
  - **+ Add** to track OpenAI or Anthropic API spend with an admin key. Saved keys show there with **Remove**.
  - Apps using the most, with **Show app**, **Quit** and **Force Quit**. Finder offers **Relaunch Finder**. Background processes can be stopped when they run under your account; system processes and ones your login session depends on stay protected.
- **•••** menu: menu bar readout, Launch at login, Quit Pulse.

## AI tools

Tools appear on their own once they're set up on the Mac. Nothing extra is downloaded or installed.

| Tool | Shows | How Pulse reads it |
|---|---|---|
| Claude Code | 5-hour and weekly % | Claude Code's login, read-only. Without one, Pulse estimates (~%, marked est.) from Claude Code's local logs using the tokens-per-percent it learned from your last exact reading, and finds your open 5-hour window and its reset time |
| Codex | 5-hour and weekly % | The Codex CLI's read-only rate-limit call |
| GitHub Copilot | Chat, completions, premium % (once you've used it) | `gh api /copilot_internal/user` with your GitHub CLI login (unofficial endpoint) |
| Gemini CLI | Tokens, last 5 hours and 7 days | Local session files in `~/.gemini/tmp` |
| Cursor (and Grok Bot, same account) | Included usage % for the current period (weekly or monthly) | The Cursor app's own sign-in, read-only (unofficial endpoint). Cursor encrypts it, so click Connect in + Add once and choose Always Allow when macOS asks; the key is passed to the reader in memory and never saved |
| Antigravity | 5-hour and weekly % | `agy usage --json` via the official Antigravity CLI (shares your desktop login), falling back to Antigravity IDE's local database |
| Neon | Compute hours vs your limit (Free plan's 100 h, or a project quota) | Neon API key in + Add → Neon → Add key |
| OpenAI API | $ this month | Costs API, admin key in + Add → API billing (advanced) |
| Anthropic API | $ this month | Cost API, admin key in + Add → API billing (advanced) |

Check what Pulse can read on your Mac (prints no keys or tokens). Add `-a` to also list tools that aren't set up:

```sh
/usr/bin/python3 ~/Applications/Pulse.app/Contents/Resources/usage_bridge.py status
```

Deciding between a plan and API billing? This adds up every Claude Code and Codex response in your local logs and prices it at standard API rates (this month, last 30 days, all time, by model). Codex's `codex-auto-review` model has no public price and is listed as unpriced. It's also in ••• → Token usage at API prices.

```sh
/usr/bin/python3 ~/Applications/Pulse.app/Contents/Resources/usage_bridge.py tokens
```

## MCP server (AI status + timers)

Pulse bundles a zero-dependency stdio MCP server (`~/Applications/Pulse.app/Contents/Resources/pulse_mcp.py`) so Codex, Claude Code, and Antigravity can read live CPU/memory/allowance status (`pulse_status`) and start, lap, pause, or stop timers and stopwatches (`clock_start`, `clock_lap`, `clock_control`, `clock_list`).

The installer offers to register it automatically, or run it anytime:

```sh
/usr/bin/python3 scripts/install-mcp.py
```

## Privacy

- Readings stay on your Mac in `~/Library/Application Support/Pulse`.
- Pulse never reads conversation text, only usage numbers.
- Logins are only sent to the service they belong to. Pulse never refreshes or edits another app's login.
- Admin keys are stored in your macOS Keychain.

## Uninstall

```sh
osascript -e 'tell application id "co.123cheese.pulsebar" to quit'
rm -rf ~/Applications/Pulse.app ~/Library/Application\ Support/Pulse
defaults delete co.123cheese.pulsebar
security delete-generic-password -s "Pulse: openai-admin-key"; security delete-generic-password -s "Pulse: anthropic-admin-key"
```

If you added the Claude Code status line, remove the Pulse `statusLine` entry from `~/.claude/settings.json` (a backup is at `settings.json.pulse-backup`) and the `PULSE USAGE ADVISORY` blocks from `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`.

## Development

```sh
./scripts/build.sh      # builds build.noindex/Pulse.app
./scripts/test.sh       # unit and native checks
open build.noindex/Pulse.app --args --capture /tmp/pulse.png   # renders the panel, menu bar and hover card to PNGs
```

Add `--detail` to capture the busiest app's detail view. To add an AI tool, write one reader function in `Integrations/usage_bridge.py` that saves a usage record, and register it in `PROVIDERS`.

Version notes are in [docs/CHANGELOG.md](docs/CHANGELOG.md).
