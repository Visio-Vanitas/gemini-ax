# gemini-ax

[中文文档](README_zh.md)

Zero-dependency macOS CLI & MCP server for driving the native **Google Gemini** desktop app in the background via macOS Accessibility (`AXUIElement`) — **without stealing window focus**.

## Why

The native macOS Gemini app exposes no AppleScript dictionary, no local HTTP API, and no deep-link text injection. `gemini-ax` wraps macOS Accessibility into:

1. **A zero-dependency Swift CLI (`gemini-ax`)** with structured JSON output, cursor-based incremental reads, multi-instance isolation, scheduling, async completion watches, and an optional file-queue bridge.
2. **A Codex-style MCP server (`gemini-ax-mcp`)** that exposes a clean tool surface (`gemini`, `gemini-reply`, `gemini-recommend`) by default so coding agents can delegate to Gemini with minimal tool-schema token overhead. A conversation target is **required** on every send (existing `conversationId`/`threadId`, `new_chat: true`, or `current: true`) so prompts never land in the wrong conversation by accident.
3. **A trusted background Unix socket proxy (`gemini-ax server`)** so sandboxed or Electron-based MCP hosts without macOS Accessibility (TCC) permission can drive Gemini safely.

## Installation

```bash
make install          # compiles cli/gemini-ax & mcp/gemini-ax-mcp and installs to ~/.local/bin
# or build only:
make build            # builds cli/gemini-ax, mcp/gemini-ax-mcp, and probe/axprobe
```

Grant Accessibility permission in **System Settings → Privacy & Security → Accessibility** to the terminal or host that runs `gemini-ax server start`.

## MCP Server (Codex-Style 2-Tool Default)

Register `~/.local/bin/gemini-ax-mcp` as a stdio MCP server in Claude Code, Codex, or any MCP client.

By default (`GEMINI_AX_MCP_TOOLS=simple`), `tools/list` advertises only **3 tools**:

| Tool | Parameters | Returns |
|---|---|---|
| `gemini` | `prompt` (required), `conversationId?` / `threadId?`, `new_chat?`, `current?`, `model?`, `mode?`, `thinking?`, `timeout_sec?`, `async?`, `notify?`, `instance?`, `pid?` | `threadId`, `conversationId`, `content` (plus `ok`, `text`, `cursor`, `partial`, `watch_id`) in both `content` and `structuredContent` |
| `gemini-reply` | `prompt` (required), `threadId` or `conversationId`, `timeout_sec?`, `async?`, `notify?`, `instance?`, `pid?` | Same structure, continuing the specified conversation |
| `gemini-recommend` | `query` (required), `limit?` | Ranked conversation candidates (`id`, `title`, `score`, `matched` tokens) by title token overlap + recency; call it first when unsure which conversation to reuse |

**Conversation targeting is enforced**: `gemini` requires one of `conversationId`/`threadId`, `new_chat: true`, or `current: true` — otherwise it returns `code: "target_required"` with recommendations instead of guessing. Ambiguous title fragments return `code: "ambiguous_conversation"` with `candidates` rather than picking one arbitrarily.

- **Power-user / legacy modes**: Set `GEMINI_AX_MCP_TOOLS=full` (or pass `--full-tools`) to also list the 11 low-level `gemini_*` AX primitives and 4 optional `bridge_*` tools, or `GEMINI_AX_MCP_TOOLS=legacy` for the v0.2.x list. All tools remain callable via `tools/call` in every mode for backward compatibility.

## Background Proxy Server (`gemini-ax server`)

Electron MCP hosts or sandboxed agents typically lack macOS TCC Accessibility permission. Start the trusted proxy once from an authorized Terminal:

```bash
gemini-ax server start      # listens on ~/.config/gemini-ax/server.sock (0600)
gemini-ax server status     # PID, trusted status, uptime, pending_watches, bridge status
gemini-ax server restart
```

- CLI and `gemini-ax-mcp` automatically route through `server.sock` when available, serializing requests per Gemini instance PID. Pass `--direct` to bypass the proxy.
- Note: `launchd` agents do not inherit TCC Accessibility (`AXIsProcessTrusted() == false`); start the server from a user session.

## CLI Usage

```bash
# Inspect & navigate
gemini-ax state
gemini-ax list [--query Q] [--limit 20]
gemini-ax recommend --query "<prompt or keywords>" [--limit 5]
gemini-ax switch --conv "<title or conv_id>"
gemini-ax read [--detail minimal|normal|full] [--since CURSOR] [--expand-thinking] [--md]
gemini-ax instances [--spawn]

# Prompting (sync & async) — a target is required: --conv <id|exact title>, --new, or --current
gemini-ax ask  --conv "<conv_id or title>" --text "Summarize this repo"
gemini-ax ask  --new --text "..." --mode task --model auto|hydrogen|neon|carbon
gemini-ax send --conv "<conv_id>" --text "Run deep analysis" --notify claude   # fire-and-forget + async wake-up

# Async completion watch & local inbox
gemini-ax watch list|add|cancel|tick
gemini-ax inbox [--agent claude] [--unacked] [--ack <watch_id>]

# Scheduling (fork-only daemon, never touches AX directly)
gemini-ax schedule --text "Daily status" --every 30m [--conv X]
gemini-ax schedule
gemini-ax unschedule --id <id>
```

## Async Agent Wake-Up (`--notify <agent>`)

When an agent uses `send --notify <agent>` (or `gemini(..., async: true, notify: "<agent>")`), or when a synchronous `ask --notify <agent>` times out while Gemini is still generating:

1. `gemini-ax` records a watch in `~/.config/gemini-ax/pending_notifications.json` (`watches.lock`).
2. `gemini-ax server` polls pending watches every 2.5s (zero AX calls when idle), applies a 2-poll idle debounce, and never hijacks the UI if the user switches conversations.
3. On completion, the full untruncated reply is atomically archived to `~/.config/gemini-ax/notifications/<watch_id>.json` (pullable via `gemini-ax inbox`), and a structured `[gemini-ax:done]` wake-up message is delivered via the optional bridge bus with exponential retry and `(agent, conv_id, reply_cursor)` deduplication.

## Optional File-Queue Bridge (`gemini-ax bridge`)

Built-in zero-dependency Swift file-queue client (default enabled, toggleable off) compatible with file-queue bridge daemons (default `/tmp/gemini_bridge`):

```bash
gemini-ax config show
gemini-ax config bridge off|on
gemini-ax bridge status|exec|http|ssh|bus|raw|gc
```

Toggle precedence: `--no-bridge` / `--bridge` > `GEMINI_AX_BRIDGE=0|1` > `~/.config/gemini-ax/config.json` > default (`true`).

## Repository Layout

```
gemini-ax/
├── cli/                     # Zero-dependency Swift CLI (compiled via `swiftc -O cli/*.swift`)
│   ├── main.swift           # Entry point & subcommand router
│   ├── Core.swift           # Constants, dual-layer flock, JSON output
│   ├── AXBase.swift         # AXUIElement primitives & multi-instance
│   ├── Conversation.swift   # Sidebar list/switch/recommend & conv-model map
│   ├── Controls.swift       # Mode / model / thinking controls
│   ├── Messaging.swift      # Inject, submit, waitIdle & virtualized transcript
│   ├── Bridge.swift         # Optional atomic file-queue bridge client
│   ├── WatchInbox.swift     # Async completion watch, bus wake-up & local inbox
│   ├── Schedule.swift       # Fork-only timer scheduler
│   ├── Server.swift         # Trusted Unix socket proxy + watcher loop
│   └── Args.swift           # CLI flag parser & usage
├── mcp/                     # Zero-dependency stdio MCP server (`swiftc -O mcp/*.swift`)
│   ├── main.swift           # JSON-RPC 2.0 router & event loop
│   ├── Transport.swift      # Newline / Content-Length stdio framing
│   ├── Client.swift         # Socket/CLI client & feature toggles
│   ├── Tools.swift          # Codex-style 3-tool default + full/legacy schemas
│   └── Executor.swift       # Argument validation & tool execution
├── probe/axprobe.swift      # Accessibility tree inspector
├── docs/
│   ├── ARCHITECTURE.md      # Module layout, data flow, lock & watch design
│   ├── CONTROLS.md          # Gemini.app AX control contract & pitfalls
│   ├── INTEGRATION.md       # Agent integration guide
│   └── controls.json        # Machine-readable control snapshot
├── Makefile
├── LICENSE                  # MIT
├── README.md
└── README_zh.md
```

## Version & License

**v0.4.0** — Tested on Gemini 1.153.4.1690 / macOS. Released under the [MIT License](LICENSE).
