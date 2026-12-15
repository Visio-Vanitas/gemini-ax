# gemini-ax

无焦点驱动 macOS Google Gemini 桌面客户端的命令行工具与 AX 控件参考。

**Gemini 全程可以留在后台，你在别的窗口工作。**

## 为什么

Gemini 桌面端没有 AppleScript 字典、没有本地 HTTP 端口、deep link 不支持注入文本。
唯一可行的程序化通道是 macOS Accessibility（AXUIElement）。

本项目把它封装成一个稳定的 CLI，并记录完整的控件契约与踩坑经验。

## 安装

```bash
make install            # 编译并安装到 ~/.local/bin/gemini-ax
# 或
make build-cli          # 只编译，产出 cli/gemini-ax
```

需要在「系统设置 → 隐私与安全性 → 辅助功能」中授权**调用方**（终端 / iTerm2）。
注意：授权的是发起调用的进程，不是 Gemini。

## 用法

```bash
gemini-ax state                          # 当前模式/模型/思考强度/是否生成中
gemini-ax list                           # 列出侧栏会话
gemini-ax switch --conv "标题或id"       # 切换会话
gemini-ax read [--detail minimal|normal|full] [--since CURSOR] [--limit N] [--md]
                                               # 读取转录（按轮次分块，支持增量游标）
gemini-ax instances [--spawn]                  # 列出 Gemini 实例 / 新开一个独立实例

gemini-ax new-chat [--mode task]         # 新建会话（可同时切 Task 模式）
gemini-ax mode task|chat                 # 切换 Chat/Task
gemini-ax model auto|hydrogen|neon|carbon
gemini-ax thinking low|medium|high

gemini-ax send --text "..." [选项]       # 注入并发送
gemini-ax ask  --text "..." [选项]       # 发送 + 等待完成 + 返回回复

gemini-ax schedule --text "..." --every 30m   # 定时任务
gemini-ax schedule                             # 列出定时任务
gemini-ax unschedule --id <id>                 # 删除定时任务

gemini-ax server start|stop|status|restart     # 后台受信任 Unix socket 代理（给 agy/MCP 等无 TCC 宿主用）
gemini-ax config [show | bridge on|off | bridge queue <path|default>]
gemini-ax bridge <status|exec|http|ssh|bus|raw|gc> [--queue default]
```

### send / ask 选项

| 选项 | 说明 |
|---|---|
| `--text <内容>` | 要发送的文本 |
| `--file <路径>` | 从文件读取（替代 --text，适合长提示词） |
| `--conv <标题\|id>` | 目标会话 |
| `--mode task\|chat` | 发送前先切模式 |
| `--model <关键词>` | 发送前先选模型 |
| `--thinking <级别>` | 发送前先设思考强度 |
| `--new` | 发送前先新建会话 |
| `--no-submit` | 只注入不发送（用于预览/调试） |
| `--wait` | 发送后等待生成完成（`ask` 默认开启） |
| `--timeout <秒>` | 等待上限，默认 300 |
| `--notify <agent>` | 完成后通过 bridge 消息总线通知该 agent |
| `--notify-mac` | 完成后发 macOS 本地通知 |

### read 的输出格式

`read` 按 Gemini 的每个 `AXRow` 把转录分成轮次：

```json
{"ok":true,"action":"read","partial":true,"turns":[
  {"role":"user","text":"..."},
  {"role":"assistant","text":"...","summary":"..."}
]}
```

- `role`: `user` 或 `assistant`
- `text`: 正文
- `summary`: 助手回复的简短摘要（可缺省）
- 加 `--md` 输出 Markdown 分块（`### User` / `### Assistant` / `<details>Thinking...`）
- 加 `--with-thinking` 才会包含 `thinking` 字段（推理步骤数组）——默认省略以省 token；折叠态思考区可加 `--expand-thinking` 临时展开读取后再自动恢复
- `--detail minimal|normal|full` 控制信息量（默认 normal）
- `--since <cursor>` 只返回该游标之后新增的 turns（游标来自上次输出；若视口滚动导致锚点丢失会置 `cursor_lost: true` 并回退全量）
- `--max-chars N` 对过长文本做尾部保留截断

### 多实例

Gemini 支持多开（`NSWorkspace.OpenConfiguration.createsNewApplicationInstance`）。
每个实例有独立的活跃会话与 per-PID 锁：

```bash
gemini-ax instances                 # 列出所有实例（index / pid / active / title）
gemini-ax instances --spawn         # 后台新开一个独立实例（不抢焦点）
gemini-ax state --instance 1        # 操作第 2 个实例
gemini-ax ask --pid 12345 ...       # 按 pid 指定实例
```

用于把定时任务或 agent 调用隔离在一个专用实例，避免和用户抢活跃会话。

输出统一为单行 JSON：

```json
{"ok":true,"action":"ask","conversation":"Gemini – ...","text":"...","elapsed_sec":29.31}
```

## 定时任务

任务存在 `~/.config/gemini-ax/schedule.json`，由一个只负责看表的调度进程驱动。

```bash
gemini-ax schedule --conv "项目X" --text "汇报进度" --every 30m
gemini-ax schedule --text "开始今天的任务" --once --at 09:30
gemini-ax schedule                    # 查看（含下次执行时间）
gemini-ax unschedule --id t1797...    # 删除
gemini-ax tick --dry-run              # 手动跑一次到期任务
```

每个任务等价于一次 `ask`（切会话 → 注入 → 提交 → 等待 → 记录结果）。
结果写入 `~/.config/gemini-ax/tick.log`。

**架构要点**：调度进程**从不访问 AX**。原因见下方「设计要点」第 6 条——
AX RPC 在 Gemini 主线程串行处理，多进程并发会互相阻塞。
调度器到点后 fork 一个一次性 `ask` 子进程执行，跑完即退。

## 完成通知 / 异步唤醒

`--notify <agent>` 让「提问的 agent」在 Gemini 答完后被唤醒，而不必阻塞等待。

```bash
# fire-and-forget：立刻返回 watch_id，答完自动投递
gemini-ax send --conv "X" --text "分析数据" --notify claude
# -> {"watch_id":"w_...","cursor":"..."}

# 同步问：正常完成时立即通知；超时也会自动转成异步监听，答案不会丢
gemini-ax ask --conv "X" --text "..." --notify claude --timeout 30

# 取结果
gemini-ax watch                 # 待完成监听列表
gemini-ax inbox --agent claude  # 已投递通知（含全文）
gemini-ax inbox --ack w_...     # 确认
```

投递是**双层**的：

1. **bridge bus 推送**（主）——目标 agent 离线时消息留在邮箱，上线 `bus recv` 即可取到
2. **本地收件箱**（兜底）——`~/.config/gemini-ax/notifications/<watch_id>.json` 保留未截断全文，
   即使网桥被关闭也能用 `inbox` 拉取

细节：bus 正文上限 4000 字符（超出截断并给 `full_result` 路径）；按
`(agent|conversation|cursor)` 去重；bus 发送失败按 5s/15s/45s/120s/300s 退避重试；
默认最长监听 1800s。若用户切走了会话，watch 会标记 `switched_away` 并暂停，不会抢回会话。

## 调用 MCP 连接器（让 Gemini 真正干活）

如果注册了本地 MCP 连接器（见 `docs/CONTROLS.md` §10.3），在文本里写 `@连接器名` 即可：

```bash
gemini-ax ask --new --mode task \
  --text "@Gemini Net Bridge 用 bridge_exec 执行 ls ~/Projects 并返回输出"
```

**关键**：`@` 提及可以直接作为纯文本写进输入框，Gemini 会自行解析并加载对应 MCP server，
不需要先输 `@` 等菜单弹出再点选（那样反而会丢失 mention token）。

## 后台服务（`gemini-ax server`）

Electron 类 MCP 宿主（如 Antigravity / agy）或沙箱进程通常没有 macOS 辅助功能（TCC）权限。
在已授权终端启动一次常驻代理即可解决：

```bash
gemini-ax server start      # 监听 ~/.config/gemini-ax/server.sock (0600)
gemini-ax server status     # 查看 PID、trusted、uptime、bridge 状态
gemini-ax server restart    # 升级二进制后重启
```

- CLI 与 `gemini-ax-mcp` 会自动探测并优先走 Unix socket 代理，按实例（PID）划分串行队列，避免锁竞争。
- 若需跳过代理直接执行，传 `--direct`。

## 可选网桥增强（`gemini-ax bridge`，默认开启，可关闭）

内置零依赖原生 Swift 文件队列客户端，直接与 `gemini-net-bridge` 的文件队列互通（默认 `/tmp/gemini_bridge`，别名 `default`/`gemini`），提供 `exec` / `http` / `ssh` / `bus` / `raw` / `gc` 能力，且无需 AX 权限。

```bash
gemini-ax bridge status                         # 查看 daemon 心跳与队列计数
gemini-ax bridge exec --cmd "uname -a"          # 原子文件队列执行宿主机命令
gemini-ax bridge bus send --to agy --text "..." # 跨 agent 邮箱投递
gemini-ax bridge gc --dry-run --queue default    # 清理 outbox/processed 过期文件
```

开关优先级（高 → 低）：`--no-bridge` / `--bridge` > `GEMINI_AX_BRIDGE=0|1` > `~/.config/gemini-ax/config.json`（`gemini-ax config bridge off|on`）> 默认开启。
关闭后，CLI 返回 `code: "bridge_disabled"`，MCP `tools/list` 自动隐藏 4 个 `bridge_*` 工具（退回 11 个纯 AX 工具），不影响任何核心 AX 功能。

## 设计要点

1. **全程不抢焦点**：只用 `AXUIElementSetAttributeValue` / `AXPerformAction`，从不调用 `activate()`。
2. **返回值不可信**：`AXPress` 可能报 `-25205` 却已成功，也可能报 `0` 却没做事。所有操作都回读状态验证。
3. **分区域查找**：窗口是 `AXSplitGroup` → `[侧栏, 分隔条, 主内容]`。
   侧栏 85 个会话行会让全树遍历从 0.1s 涨到 29s，因此主内容区的查找一律跳过侧栏。
4. **有界遍历**：主内容是 WKWebView，个别节点会让 AX 调用长时间阻塞，遍历必须设深度与节点上限。
5. **必须设 messaging timeout**：否则大树上会静默丢子树（实测 68 个会话变 0 个）。
6. **AX 调用不可并发**：AX RPC 在 Gemini.app 主线程与 WebKit 串行处理，
   多进程同时遍历会撞超时挂起，且活跃会话会被互相切换。
   因此常驻的调度进程绝不碰 AX，只 fork 一次性子进程执行。
7. **launchd 不可用**：launchd 拉起的进程 `AXIsProcessTrusted() == false`，
   拿不到辅助功能权限。必须由用户会话启动（终端里 `nohup` 可行）。

## 已知限制

| 限制 | 说明 |
|---|---|
| 转录区虚拟化 | `read` 只返回视口内节点，不是完整历史 |
| 思考强度条件显示 | 只有部分模型变体暴露 `Thinking level` 选项；否则返回明确错误 |
| 模式切换器 | 已有会话中可能不渲染 Chat/Task 切换器；`new-chat --mode task` 最可靠 |
| 长时运行退化 | Gemini 运行数天后 AX 响应会显著变慢，重启可恢复（实测 controls 从 1.8s 退化到 >90s） |
| 推理与正文混杂 | 二者同为 `AXStaticText`，需启发式区分 |
| 输出只有视口内容 | `read`/`ask` 返回的都带 `partial: true`，不含滚动区外的历史 |
| 删除会话 | 未实现（v0.2 待办）：Delete 菜单项不响应 AX 动作，确认框时隐时现 |

## 目录

```
gemini-ax/
├── cli/gemini-ax.swift      # CLI 源码
├── mcp/gemini-ax-mcp.swift  # MCP server（11 个 AX 工具 + 4 个可选 bridge 工具）
├── probe/axprobe.swift      # 控件探查器
├── docs/
│   ├── CONTROLS.md          # 控件契约与全部踩坑记录
│   ├── INTEGRATION.md       # 接入各类 agent 的指南
│   └── controls.json        # 机器可读控件快照
└── Makefile
```

## 探查器

```bash
make build-probe
./probe/axprobe state                    # 环境摘要
./probe/axprobe controls                 # 所有可交互控件
./probe/axprobe tree --depth 8           # AX 树
./probe/axprobe dump "#send_button"      # 单元素全属性
./probe/axprobe popover "#tab_stop_model_selector"
```

## 版本

当前 **v0.2.2**。针对 Gemini 1.153.4.1690 / macOS 27.2.0 实测。UI 改版后请重新运行
`make controls && make json` 并更新 `docs/CONTROLS.md`。

### 待办（v0.3）

- 会话删除（Delete 菜单项不响应 AX 动作，需另找通道）
- 思考强度在部分模型上不显示选项
- 转录区虚拟化：考虑用滚动 + 差量补齐历史
