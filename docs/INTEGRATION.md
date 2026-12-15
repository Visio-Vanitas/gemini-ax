# 快速接入

把 `gemini-ax` 接进各类 coding agent，让它能驱动 Gemini 桌面客户端。

**两种接入粒度：**

- **CLI**（推荐）— 任何能执行 shell 的 agent 都可用，零配置
- **MCP**（可选）— 通过 `gemini-ax-mcp` 以结构化工具形式暴露，模型更容易正确调用

---

## 0. 前置

```bash
cd ~/Projects/swift/gemini-ax
make install          # 安装 ~/.local/bin/gemini-ax 与 ~/.local/bin/gemini-ax-mcp
gemini-ax state       # 验证 CLI：应返回 JSON
```

**必须授权辅助功能**：系统设置 → 隐私与安全性 → 辅助功能 → 添加**发起调用的程序**
（终端 / iTerm2 / 或运行 agent 的那个 App）。

> 注意授权对象是调用方，不是 Gemini。

---

## 1. 直接 CLI 调用（通用）

任何 agent 只要能跑 shell 即可，无需配置：

```bash
gemini-ax ask --new --mode task --text "你的任务" --timeout 300
gemini-ax ask --conv "某会话标题" --text "继续"
gemini-ax list
gemini-ax state
```

返回单行 JSON，直接给模型读：

```json
{"ok":true,"action":"ask","conversation":"Gemini – ...","text":"...","elapsed_sec":26.3}
```

---

## 2. MCP Server（`gemini-ax-mcp`）

`gemini-ax-mcp` 是单文件 Swift 实现的标准 stdio MCP server（JSON-RPC 2.0，同时兼容换行分隔 JSON 与 `Content-Length` 帧格式，零第三方依赖），内部直接调用 `gemini-ax` CLI，不重复实现 AX 逻辑。

- **CLI 查找顺序**：`GEMINI_AX_BIN` 环境变量 → 同目录 `gemini-ax` → `../cli/gemini-ax` → `~/.local/bin/gemini-ax` → `PATH`
- **默认暴露的工具（Codex 风格门面，3 个工具）**：
  - `gemini`：`{ prompt, conversationId? | threadId?, new_chat?, current?, model?, mode?, thinking?, timeout_sec?, async?, notify? }`
    发送并等待回复，返回 `threadId` / `conversationId` / `content`（同时保留原有的 `ok` / `text` / `cursor` / `watch_id` 字段，并附带 `structuredContent`）
  - `gemini-reply`：`{ prompt, threadId | conversationId }` 续聊同一会话，返回结构同上
  - `gemini-recommend`：`{ query, limit? }` 按提示词与标题的 token 重合度 + 最近使用推荐候选会话（`id`/`title`/`score`/`matched`）
  - **强制定位**：`gemini` 必须给出 `conversationId`/`threadId`、`new_chat: true` 或 `current: true` 之一，否则返回 `code: "target_required"` 与推荐；标题有歧义时返回 `code: "ambiguous_conversation"` 与 `candidates`
- **完整工具视图**（用于调试或直接调用底层原语）：
  - `GEMINI_AX_MCP_TOOLS=full`（或 `--full-tools`）：暴露 3 个门面工具 + 11 个 `gemini_*` 原语 + 4 个可选 `bridge_*` 工具
  - `GEMINI_AX_MCP_TOOLS=legacy`：暴露 v0.2.x 的 15 个工具（11 个 `gemini_*` + 4 个 `bridge_*`）
  - 无论 `tools/list` 展示哪种视图，`tools/call` 始终接受全部工具名（向后兼容）
  - 底层原语包括：`gemini_state` / `gemini_list`（默认 `limit=20`，支持 `query`）/ `gemini_switch` / `gemini_read`（默认 `detail=minimal`，支持 `since` 游标）/ `gemini_send` / `gemini_ask` / `gemini_new_chat` / `gemini_set_mode` / `gemini_set_model` / `gemini_set_thinking` / `gemini_instances`，以及可选网桥 `bridge_status` / `bridge_exec` / `bridge_bus` / `bridge_raw`
- 删除会话（`gemini-ax delete`）属于破坏性操作，默认不暴露为 MCP 工具。

### Claude Code

CLI 方式已可直接使用。若要作为 MCP 工具，注册一个 stdio server：

```bash
claude mcp add gemini-ax -- ~/.local/bin/gemini-ax-mcp
```

写入 `~/.claude.json` 的形式：

```json
{
  "mcpServers": {
    "gemini-ax": {
      "type": "stdio",
      "command": "/Users/<you>/.local/bin/gemini-ax-mcp",
      "args": []
    }
  }
}
```

### Codex CLI

编辑 `~/.codex/config.toml`：

```toml
[mcp_servers.gemini_ax]
command = "/Users/<you>/.local/bin/gemini-ax-mcp"
args = []
startup_timeout_sec = 30
```

Codex 的 CLI 也可直接调用 `gemini-ax`，无需 MCP。

### Antigravity (agy)

用 agy 原生命令注册（**不要**手写 `~/.gemini/antigravity/mcp_config.json`——
那个文件是空的、不是 agy 实际读取的位置，写了也不会生效）：

```bash
agy mcp add --type stdio gemini-ax ~/.local/bin/gemini-ax-mcp
agy mcp list | grep gemini-ax     # 确认 enabled
```

工具 schema 会写到 `~/.gemini/antigravity/mcp/gemini-ax/`（默认 2 个，`GEMINI_AX_MCP_TOOLS=full` 时 13~17 个 json）。

**关键：先启动常驻 server**

agy 是 Electron 应用，它 spawn 的进程拿不到辅助功能（TCC）权限，
直接调用 AX 会失败。必须先在**已授权的终端**里启动一次 server：

```bash
gemini-ax server start     # 之后所有 CLI / MCP 调用自动走 unix socket 代理
gemini-ax server status    # 确认 running: true, trusted: true
```

server 未运行且调用方无权限时，CLI 会返回明确指引（`code: "server_not_running"`），
而不是静默失败。`gemini-ax-mcp` 会自动探测并优先走代理。

### 其他 agent（opencode / 任意 MCP 客户端）

统一使用 `gemini-ax-mcp` 这个 stdio server，按各客户端格式填写
`command` + `args` 即可。找不到配置文件时，通常支持：

```bash
# 大多数客户端支持环境变量或命令行注册
<your-agent> mcp add gemini-ax -- ~/.local/bin/gemini-ax-mcp
```

---

## 3. 也可以用现成的 bridge MCP

如果本机已跑 `gemini-net-bridge`，它自带 `gemini_ui_*` 工具
（`gemini_ui_send` / `gemini_ui_switch` / `gemini_ui_read`）：

```json
{
  "mcpServers": {
    "gemini-bridge": {
      "command": "/tmp/gemini_bridge/bin/gemini-bridge",
      "args": ["mcp", "--queue", "/tmp/gemini_bridge"]
    }
  }
}
```

区别：bridge 版是**通过常驻 daemon 执行**，适合多 agent 共享；`gemini-ax-mcp`
是**独立直连**，适合单 agent 或无需 daemon 的场景。

---

## 4. 给模型的使用规范（重要）

把下面这段放进 agent 的 system prompt 或 skill：

```markdown
## 使用 gemini-ax 驱动 Gemini 桌面客户端

### 默认工具（Codex 风格 2 工具）
- `gemini({ prompt })` → 开始新会话并等待回复，返回 `threadId` / `conversationId` / `content`
- `gemini-reply({ prompt, threadId })` → 继续已有会话
- `async: true` + `notify: "<agent>"` 可发完即走，完成后通过 bridge inbox 唤醒

### 优先复用对话
默认不要新建会话。先用已有 `threadId` 调 `gemini-reply`；
需要找已有会话时用 CLI `gemini-ax list` / MCP `gemini_list`（`GEMINI_AX_MCP_TOOLS=full`）。
只有主题确实无关时才调 `gemini({ prompt })`（CLI 为 `ask --new`）。

新建会话会消耗额度、把侧栏弄乱，而且 Gemini 看不到之前的上下文。

### 同步与异步
- 需要拿到回复：用 `gemini` / `gemini-reply`（CLI 为 `gemini-ax ask`），会等到生成完成或超时
- 仅投递不等待 / 预填草稿：传 `async: true`（CLI 为 `gemini-ax send`，可用 `--no-submit` 仅填框）

### 何时用 Task 模式
- 需要执行命令、读写文件、调用 MCP 连接器 → `mode: "task"`
- 纯问答、写作、分析 → 默认 chat 模式即可

### 调用 MCP 连接器
在文本里写 `@连接器名` 即可，Gemini 会自行解析：
    gemini-ax ask --conv "X" --text "@Gemini Net Bridge 执行 ls ~/Projects"
不要先输 @ 等菜单弹出再点选——直接写进文本更可靠。

### 超时
复杂任务给足时间：`timeout_sec: 600`（CLI 为 `--timeout 600`）。默认 300 秒。
超时会返回 `isError: true`（`ok: false`）和已采集的部分输出。

### 不要做的事
- 不要在生成中切换模式（会失败）
- 不要把 `gemini_ax read` 的输出当作完整对话历史（转录区是虚拟化的，只返回当前视口内可见节点，`partial: true`）
- 删除会话需显式使用 CLI（`gemini-ax delete`）或手动操作
```

---

## 5. 验证接入

```bash
# 1. CLI 可用
gemini-ax state

# 2. MCP 握手与工具列表
printf '%s\n%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"smoke","version":"0.1"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | ~/.local/bin/gemini-ax-mcp

# 3. MCP 真实调用（查询当前状态）
printf '%s\n' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"gemini_state","arguments":{}}}' \
  | ~/.local/bin/gemini-ax-mcp

# 4. 端到端
gemini-ax ask --new --mode task --text "回复 OK" --timeout 60
```

---

## 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `Accessibility permission not granted` | 调用方未授权 | 系统设置添加终端/App |
| `Gemini is not running` | App 未启动 | `open -a Gemini` |
| `gemini-ax CLI binary not found` | 未安装或不在默认路径 | 运行 `make install` 或设置 `GEMINI_AX_BIN` |
| `composer 不可写` | 应用忙或界面变更 | 重启 Gemini |
| 命令突然很慢（>10s） | Gemini 长跑后 AX 退化 | 重启 Gemini |
| `submit failed` | send_button 未变 enabled | 检查输入是否为空 |
| `thinking level unavailable` | 该模型不暴露强度选项 | 正常现象 |
| `server_not_running` | 常驻 server 未启动且调用方无 AX 权限 | 在已授权终端执行 `gemini-ax server start` |

---

## 9. 定时任务

`gemini-ax` 自带一个轻量调度器：任务存在 `~/.config/gemini-ax/schedule.json`，
由一个只负责看表的调度守护进程（`gemini-ax daemon`，在首次 `schedule` 时自动拉起）每分钟执行到期任务。

```bash
# 每 30 分钟，向指定会话追问进度
gemini-ax schedule --conv "项目 X" --text "汇报当前进度" --every 30m

# 一次性，明天 09:30
gemini-ax schedule --text "开始今天的任务" --once --at 09:30

# 查看 / 删除
gemini-ax schedule
gemini-ax unschedule --id t1737...

# 手动触发一次（调试用）
gemini-ax tick --dry-run
```

**为什么不用 launchd**：launchd 拉起的进程 `AXIsProcessTrusted() == false`，
拿不到辅助功能权限；调度守护进程因此由用户会话启动（首次 `schedule` 时自动 spawn，
或手动 `gemini-ax schedule` 触发检查），它本身不碰 AX，到点后 fork 一次性 `ask` 子进程执行。

**任务语义**：每个任务等价于一次 `ask`——切会话 → 注入 → 提交 → 等待 → 记录结果。
任务执行结果写入 `~/.config/gemini-ax/tick.log`。

**注意**：Gemini 正在生成时，`tick` 会跳过该任务并顺延到下一周期，不会打断已有回复。

---

## 10. 完成通知

长任务跑完后，可以让它主动通知调用方，而不必轮询。

```bash
# 通过 gemini-net-bridge 的消息总线通知某个 agent
gemini-ax ask --conv "X" --text "分析这份数据" --notify claude

# 发 macOS 本地通知
gemini-ax ask --conv "X" --text "分析这份数据" --notify-mac
```

`--notify <agent>` 依赖 `/tmp/gemini_bridge`（bridge 在跑才生效），
消息会进入该 agent 的 bus 队列，对方用 `bus_recv --agent <name>` 读取。

---

## 11. 回复清洗

`ask` 返回的 `text` **只包含本轮新增的回复**，不是整个视口。

实现方式：注入前记录视口基线文本，结束后做内容差分；
若内容完全重复（例如连续两次问同一问题）导致差分为空，
则回退到「轮次数是否增加」判断，取最后一条非提问文本。

这样可以把推理步骤、旧消息、UI 噪声挡在外面。

---

## 12. 会话与模型的对应关系

Gemini 的模型选择是**按会话独立保存**的（切换会话后模型会跟着变）。

`gemini-ax` 会在本地记录每个会话用过的模型：

```
~/.config/gemini-ax/conv_models.json
```

`gemini-ax list` 会带上已记录的模型：

```json
{"id":"sidebar.conversation.c_xxx","title":"...","model":"Carbon"}
```

`ask --model X` 的语义是：**只有当前模型与 X 不同时才切换**，
相同则跳过（避免多余的弹出菜单操作）。

---

## 13. 并发安全（双层文件锁）

`gemini-ax` 用两层 `flock(2)` 文件锁避免多进程互相踩踏：

| 锁 | 文件 | 持有范围 |
|---|---|---|
| `session.lock` | `~/.config/gemini-ax/session.lock` | 整个写 / 切会话操作（`switch`/`send`/`ask`/`new-chat`） |
| `ax.lock` | `~/.config/gemini-ax/ax.lock` | 单次 AX 读写的临界区 |

**为什么需要**：AX RPC 在 Gemini.app 主线程与 WebKit 串行处理，
多进程同时遍历会撞超时挂起，而且活跃会话会被互相切乱。

`ask` 在等待回复的轮询休眠期间**释放 `ax.lock`**，因此长任务进行中
`state` / `list` / `read` 仍然能秒回（实测 0.1s）。

拿不到锁时不会永久阻塞，而是超时后返回：

```json
{"ok":false,"action":"ask","code":"busy","error":"another gemini-ax session operation is in progress (session.lock timeout after 15s)"}
```

遇到 `code: "busy"` 就稍后重试，不要换参数硬冲。
