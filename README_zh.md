# gemini-ax

[English](README.md)

零第三方依赖的 macOS 命令行工具与 MCP server，通过 macOS Accessibility（`AXUIElement`）**无焦点后台驱动**原生 Google Gemini 桌面客户端。

**Gemini 全程可以留在后台，你在别的窗口工作。**

## 为什么

Gemini 桌面端没有 AppleScript 字典、没有本地 HTTP 端口、deep link 不支持注入文本。`gemini-ax` 把 macOS Accessibility 封装为：

1. **零依赖 Swift CLI（`gemini-ax`）**：统一单行 JSON 输出、游标增量读取、多开实例隔离、定时任务、异步完成监听与可选文件队列网桥。
2. **贴近 Codex 风格的 MCP server（`gemini-ax-mcp`）**：默认仅暴露 `gemini` / `gemini-reply` / `gemini-recommend` 三个核心工具，大幅降低工具 schema token 开销并减少模型选错工具的概率；每次发送**强制要求指定会话目标**（既有 `conversationId`/`threadId`、`new_chat: true` 或 `current: true`），防止提示词误发到别的会话。
3. **后台受信任 Unix socket 代理（`gemini-ax server`）**：让无 macOS 辅助功能（TCC）权限的 Electron MCP 宿主或沙箱进程安全调用 Gemini。

## 安装

```bash
make install            # 编译并原子安装到 ~/.local/bin/gemini-ax 与 ~/.local/bin/gemini-ax-mcp
# 或仅编译：
make build              # 编译 cli/gemini-ax、mcp/gemini-ax-mcp 与 probe/axprobe
```

需要在「系统设置 → 隐私与安全性 → 辅助功能」中授权启动 `gemini-ax server start` 的终端或宿主进程。

## MCP Server（默认 Codex 风格 3 工具门面）

将 `~/.local/bin/gemini-ax-mcp` 注册为 stdio MCP server 即可接入 Claude Code、Codex 或其他 MCP 客户端。

默认（`GEMINI_AX_MCP_TOOLS=simple`）下，`tools/list` 仅暴露 **3 个工具**：

| 工具 | 参数 | 返回 |
|---|---|---|
| `gemini` | `prompt`（必填）、`conversationId?`/`threadId?`、`new_chat?`、`current?`、`model?`、`mode?`、`thinking?`、`timeout_sec?`、`async?`、`notify?`、`instance?`、`pid?` | 同时在 `content` 与 `structuredContent` 返回 `threadId`、`conversationId`、`content`（及兼容字段 `ok`、`text`、`cursor`、`partial`、`watch_id`） |
| `gemini-reply` | `prompt`（必填）、`threadId` 或 `conversationId`、`timeout_sec?`、`async?`、`notify?`、`instance?`、`pid?` | 续聊指定会话，返回同结构字段 |
| `gemini-recommend` | `query`（必填）、`limit?` | 按提示词与标题的 token 重合度 + 最近使用给候选会话排序（`id`/`title`/`score`/`matched`），不确定该用哪个会话时先调它 |

**强制定位会话目标**：`gemini` 必须提供 `conversationId`/`threadId`、`new_chat: true` 或 `current: true` 之一，否则返回 `code: "target_required"` 并附带推荐，而不是自行猜测；标题片段有歧义时返回 `code: "ambiguous_conversation"` 与 `candidates`，而不是随便挑一个。

- **完整/旧版工具列表**：设置 `GEMINI_AX_MCP_TOOLS=full`（或传 `--full-tools`）可在 `tools/list` 展开全部 11 个底层 `gemini_*` 原语 + 4 个可选 `bridge_*` 工具；设为 `legacy` 返回 v0.2.x 列表。无论哪种模式，所有工具在 `tools/call` 中始终向后兼容可调用。

## 后台服务（`gemini-ax server`）

Electron 类 MCP 宿主或沙箱进程通常没有 macOS 辅助功能权限。在已授权终端启动一次常驻代理即可：

```bash
gemini-ax server start      # 监听 ~/.config/gemini-ax/server.sock (0600)
gemini-ax server status     # 查看 PID、trusted、uptime、pending_watches、bridge 状态
gemini-ax server restart    # 升级二进制后重启
```

- CLI 与 `gemini-ax-mcp` 自动探测并走 `server.sock` 代理，按实例 PID 串行调度；传 `--direct` 可绕过代理。
- `launchd` 拉起的进程无 TCC 权限（`AXIsProcessTrusted() == false`），需在用户终端会话启动。

## CLI 常用命令

```bash
gemini-ax state                                # 当前模式/模型/思考强度/是否生成中
gemini-ax list [--query Q] [--limit 20]        # 列出/过滤侧栏会话
gemini-ax recommend --query "提示词或关键词"    # 推荐相关会话（token 重合度 + 最近使用）
gemini-ax switch --conv "标题或id"              # 切换会话
gemini-ax read [--detail minimal|normal|full] [--since CURSOR] [--expand-thinking] [--md]
gemini-ax instances [--spawn]                  # 列出实例 / 后台新开独立实例

# 发送必须指定目标：--conv <id|精确标题> / --new / --current 三选一
gemini-ax ask  --conv "c_xxx 或标题" --text "..."
gemini-ax ask  --new --text "..." --mode task --model auto|hydrogen|neon|carbon
gemini-ax send --conv "..." --text "..." --notify claude    # 异步发送，完成后自动唤醒目标 agent

gemini-ax watch list|add|cancel|tick           # 管理异步完成监听
gemini-ax inbox [--agent claude] [--unacked] [--ack <watch_id>]

gemini-ax schedule --text "..." --every 30m    # 定时任务（fork 一次性子进程执行，调度器不碰 AX）
gemini-ax schedule
gemini-ax unschedule --id <id>
```

## 异步完成监听与 Agent 唤醒（`--notify <agent>`）

使用 `send --notify <agent>`（或 MCP `gemini(..., async: true, notify: "<agent>")`），或同步 `ask --notify <agent>` 超时但仍在生成时：

1. 自动向 `~/.config/gemini-ax/pending_notifications.json` 登记监听项并返回 `watch_id`。
2. `gemini-ax server` 后台每 2.5s 巡检（无待监听项时零 AX 调用），采用连续 2 次空闲防抖，且在用户切会话时绝不强行抢回会话。
3. 生成完成后先原子落盘全文至 `~/.config/gemini-ax/notifications/<watch_id>.json`（可用 `gemini-ax inbox` 拉取/确认），再通过可选网桥总线投递结构化 `[gemini-ax:done]` 唤醒消息（支持离线留存、退避重试与 `(agent, conv_id, reply_cursor)` 幂等去重）。

## 可选文件队列网桥（`gemini-ax bridge`，默认开启，可关闭）

内置零依赖原生 Swift 文件队列客户端（默认 `/tmp/gemini_bridge`），提供 `exec` / `http` / `ssh` / `bus` / `raw` / `gc` 能力，无需 AX 权限：

```bash
gemini-ax config show
gemini-ax config bridge off|on
gemini-ax bridge status|exec|http|ssh|bus|raw|gc
```

开关优先级：`--no-bridge` / `--bridge` > `GEMINI_AX_BRIDGE=0|1` > `~/.config/gemini-ax/config.json` > 默认开启。

## 设计要点与已知限制

- **全程不抢焦点**：仅用 `AXUIElement` 读写，绝不调用 `activate()`；所有动作回读验证。
- **分区域有界遍历**：跳过侧栏避免全树退化，统一设置 messaging timeout 与双层 `flock` 并发保护。
- **转录区虚拟化**：`read` / `ask` 仅覆盖当前视口内节点（`partial: true`），建议配合 `--since <cursor>` 增量读取。
- 详细架构与模块划分见 `docs/ARCHITECTURE.md`，控件契约与踩坑记录见 `docs/CONTROLS.md`，Agent 接入指南见 `docs/INTEGRATION.md`。

## 目录结构

```
gemini-ax/
├── cli/                     # CLI 多文件源码（Core/AXBase/Conversation/Controls/Messaging/Bridge/WatchInbox/Schedule/Server/Args/main）
├── mcp/                     # MCP server 多文件源码（Transport/Client/Tools/Executor/main）
├── probe/axprobe.swift      # 控件探查器
├── docs/
│   ├── ARCHITECTURE.md      # 架构、模块划分、锁模型与异步监听说明
│   ├── CONTROLS.md          # 控件契约与踩坑记录
│   ├── INTEGRATION.md       # Agent 接入指南
│   └── controls.json        # 机器可读控件快照
├── Makefile
├── LICENSE                  # MIT
├── README.md
└── README_zh.md
```

## 版本与协议

当前 **v0.4.0**。采用 [MIT License](LICENSE) 开源。
