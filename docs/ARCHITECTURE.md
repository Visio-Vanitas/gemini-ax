# gemini-ax Architecture (v0.4.0)

`gemini-ax` is a zero-dependency Swift codebase compiled directly with `swiftc -O` (single-module multi-file layout per binary).

## 1. Module Layout

### CLI (`cli/*.swift` → `cli/gemini-ax`)

| File | Responsibility |
|---|---|
| `Core.swift` | Global constants (`C`, version), per-PID dual-layer `flock` (`session.lock` / `ax.lock`), unified single-line JSON output (`Out`, `fail`, `emitJSONDict`). |
| `AXBase.swift` | macOS `AXUIElement` primitives, bounded tree traversal (sidebar-skipping optimization), window resolution (`kAXMainWindow` → `kAXWindows`), multi-instance discovery & background spawn. |
| `Conversation.swift` | Sidebar conversation listing, switching, current `conv_id` extraction, conversation recommendation/scoring (`recommend`), and `conv_models.json` persistence. |
| `Controls.swift` | Mode (`chat`/`task`), model (`auto`/`hydrogen`/`neon`/`carbon`), and thinking level (`low`/`medium`/`high`) switching with post-action state readback verification. |
| `Messaging.swift` | Composer injection, submit, `waitIdle` polling (`stop_button` debounce), virtualized transcript reading (`readVisible`/`readTurns`), cursor incremental diff (`--since`), `--expand-thinking` temporary expand+restore, and `currentTurnCount()`. |
| `Bridge.swift` | Optional file-queue bridge client (`config.json` toggle, 35s heartbeat fast-fail, atomic `.tmp → rename` inbox submission, `.result.json` polling via `CFAbsoluteTimeGetCurrent()`, `bridge gc`). |
| `WatchInbox.swift` | Completion notifications (`notifyViaBus`, `notifyMacOS`), async completion watch state machine (`pending_notifications.json` + `watches.lock`), durable local archive (`notifications/<watch_id>.json`), `(agent|conv_id|reply_cursor)` dedup, and `inbox` list/ack. |
| `Schedule.swift` | Fork-only timer scheduler (`schedule.json`, `daemon`, `tick`, time parsing). The daemon never touches AX directly; it forks one-shot `ask` child processes. |
| `Server.swift` | Background trusted Unix socket proxy (`~/.config/gemini-ax/server.sock`, `0600`), per-PID read/write serial queues, `--direct` worker dispatch, transparent CLI proxy + auto-start, and 2.5s background `watcherQueue`. |
| `Args.swift` | CLI argument struct (`Args`), flag parser (`parseArgs`), and `usage()`. |
| `main.swift` | Top-level entry point: fast non-AX command dispatch (`watch`/`inbox`/`config`/`bridge`/`server`/`instances`/`schedule`), proxy handoff, single-instance AX binding, and AX subcommand router. |

### MCP Server (`mcp/*.swift` → `mcp/gemini-ax-mcp`)

| File | Responsibility |
|---|---|
| `Transport.swift` | Stdio JSON-RPC framing (`StdioReader`/`writeFrame`), supporting both newline-delimited JSON and LSP `Content-Length` framing. |
| `Client.swift` | CLI binary discovery, subprocess execution, direct Unix socket client (`server.sock`), bridge toggle (`isBridgeEnabled`), and toolset mode (`mcpToolsetMode`: `simple` / `full` / `legacy`). |
| `Tools.swift` | MCP tool schema definitions: default Codex-style 3-tool surface (`gemini`, `gemini-reply`, `gemini-recommend`), 11 low-level `gemini_*` AX primitives, and 4 optional `bridge_*` tools. |
| `Executor.swift` | Argument validation, tool-to-CLI/socket dispatch, Codex-aligned response enrichment (`threadId`/`conversationId`/`content` + `structuredContent`), and `--direct` bypass for `bridge_*`. |
| `main.swift` | JSON-RPC 2.0 request handler (`initialize`, `ping`, `tools/list`, `tools/call`) and stdio event loop. |

## 2. Request & Data Flow

```
MCP Client (Claude / Codex / Electron Host)
   │  stdio JSON-RPC 2.0
   ▼
gemini-ax-mcp (mcp/*.swift)
   ├── AX tools (gemini / gemini-reply / gemini_*) ──► ~/.config/gemini-ax/server.sock (0600)
   │                                                          │
   │                                                          ▼
   │                                            gemini-ax server (trusted Terminal session)
   │                                              ├─ per-PID read/write serial DispatchQueues
   │                                              ├─ spawns short-lived `gemini-ax --direct ...`
   │                                              └─ background watcherQueue (every 2.5s when non-empty)
   │
   └── Bridge tools (bridge_*) ──► `gemini-ax --direct bridge ...` ──► /tmp/gemini_bridge (atomic file queue)
```

## 3. Concurrency & Lock Model

macOS Accessibility RPCs execute serially on `Gemini.app` main thread + WebKit. Concurrent AX traversal from multiple processes causes hangs or unintended conversation switching.

1. **Dual-layer per-PID `flock`** (`~/.config/gemini-ax/session-<pid>.lock` & `ax-<pid>.lock`):
   - **Lock ordering invariant**: always acquire `session.lock` outside `ax.lock`, never the reverse.
   - `session.lock` is held across multi-step write/switch flows (`send`, `ask`, `switch`, `--expand-thinking`).
   - `ax.lock` is held only for short individual AX calls and **released during `waitIdle` sleep intervals**, allowing concurrent read-only `state`/`list` calls without blocking.
2. **Server per-PID serial queues**: `gemini-ax server` classifies incoming socket jobs into `read_pid_<pid>` / `write_pid_<pid>` serial queues and isolates each AX call in a short-lived `--direct` worker.
3. **TCC Accessibility Boundary**: Electron MCP hosts and `launchd` agents do not receive macOS Accessibility permission (`AXIsProcessTrusted() == false`). Running `gemini-ax server start` once in an authorized Terminal lets all untrusted clients communicate safely over `0600` Unix socket.

## 4. Async Completion Watch & Agent Wake-Up

1. `send --notify <agent>` (or `ask --notify <agent>` on timeout) records a `PendingWatch` in `~/.config/gemini-ax/pending_notifications.json` under `watches.lock` and returns `watch_id`.
2. `gemini-ax server` runs `watcherQueue` every 2.5s (zero AX calls when the watch list is empty).
3. Completion requires **2 consecutive non-generating polls** after `seenGenerating == true` (or after a 6s/15s grace period). If the user switches the target PID to a different `conv_id`, the watch marks `switchedAway = true` and waits without hijacking the UI.
4. Once complete, the full untruncated reply is atomically written to `~/.config/gemini-ax/notifications/<watch_id>.json` (`gemini-ax inbox`), then pushed via `bridge bus_send` with exponential retry (`5s → 15s → 45s → 120s → 300s`) and `(agent|conv_id|reply_cursor)` deduplication (`watch_dedup.json`).
