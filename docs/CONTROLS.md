# Gemini 桌面端 AX 控件参考

> 目标：`/Applications/Gemini.app`（bundle id `com.google.GeminiMacOS`）
> 实测版本：**1.153.4.1690**（内部代号 Janus，原生 Swift + WKWebView）
> 实测时间：2026-12-14
> 实测平台：macOS 27.2.0 / arm64

本文档记录通过 macOS Accessibility API（AXUIElement）探测到的所有可交互控件。
所有条目均来自 `probe/axprobe` 的真机输出，未经验证的项目会明确标注「推测」。

---

## 1. 快速开始

```bash
cd probe
swiftc -O axprobe.swift -o axprobe

./axprobe state                    # 窗口/焦点/权限摘要
./axprobe tree --depth 8           # 完整 AX 树（人读）
./axprobe controls                 # 所有可交互控件
./axprobe controls --json          # 同上，JSON
./axprobe dump "#send_button"      # 单个元素全属性
./axprobe popover "#tab_stop_model_selector"   # 展开菜单并抓取内容
```

前置条件：终端（或调用方）需要在「系统设置 → 隐私与安全性 → 辅助功能」中被授权。

---

## 2. 三个必须遵守的约束

这三条是所有自动化代码的地基，违反任意一条都会导致难以排查的静默失败。

### 2.1 必须设置 messaging timeout

```swift
let appEl = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(appEl, 8.0)   // 不设这行会导致丢子树
```

**现象**：不设置时，遍历 2000+ 节点的树会出现部分子树静默丢失——`AXUIElementCopyAttributeValue` 返回失败，`axAttr` 返回 `nil`，调用方以为该节点没有子节点。
**实测案例**：侧栏 68 个会话，未设 timeout 时遍历结果为 0；设置后稳定 68 个。

### 2.2 `AXEnabled` 在 `AXTextArea` 上不可靠

**实测**：输入框 `AXEnabled` 返回 `false`，但 `AXValue` 完全可写，写完后 `send_button` 会正常从 disabled 变 enabled。

正确判据：

```swift
var settable: DarwinBoolean = false
AXUIElementIsAttributeSettable(composer, kAXValueAttribute as CFString, &settable)
// settable.boolValue == true 才代表可写
```

### 2.3 全程不抢焦点

`AXUIElementSetAttributeValue` 与 `AXUIElementPerformAction(AXPress)` 都不会改变前台应用。
**实测**：在「Slay the Spire 2」保持前台的情况下完成注入 + 发送，`frontmost` 全程未变。

唯一例外：`NSRunningApplication.activate()` 会抢焦点——**不要用**。如果需要关闭弹窗，用 `CGEvent` 定向投递 Escape：

```swift
(CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true))?.postToPid(pid)
```

---

## 3. 控件总表

共探测到 **104 个可交互控件**（当前窗口状态）。按区域分组如下。

### 3.1 应用级 / 窗口

| 角色 | identifier | 说明 |
|---|---|---|
| `AXWindow/AXStandardWindow` | — | 主窗口，动作 `AXRaise`。title 形如 `Gemini – <会话标题>` |
| `AXMenuBar` | — | 标准菜单栏（File / Edit / View / Chats / Window） |

**重要**：`kAXWindowsAttribute` 在某些状态下返回**空数组**，但 `kAXFocusedWindowAttribute` 正常。
`AXChildren` 则包含 `[AXWindow, AXMenuBar]`。取根节点时应按此优先级回退：

```swift
if let w = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !w.isEmpty { return w }
if let f = axAttr(appEl, kAXFocusedWindowAttribute) as! AXUIElement? { return [f] }
return axChildren(appEl)
```

### 3.2 侧栏

| 角色 | identifier | description | 动作 | 说明 |
|---|---|---|---|---|
| `AXButton` | `sidebar_header_search` | `Search` | AXPress | 搜索，快捷键 ⇧⌘F |
| `AXButton` | `sidebar_toggle` | `Toggle sidebar` | AXPress | 切换侧栏，⌃⌘S |
| `AXButton` | — | `New chat` | AXPress | 新建会话，⇧⌘O |
| `AXButton` | — | `Library` / `Images` / `Scheduled` / `Customise` / `Videos` | AXPress | 各功能页入口 |
| `AXButton` | `newNotebookRow` | `New notebook` | AXPress | 新建笔记本 |
| `AXButton` | `sidebar.conversation.c_<hash>` | `<会话标题>` | AXPress, AXShowMenu | **会话条目** |
| `AXOutline` | — | `Sidebar` | — | 侧栏容器 |
| `AXMenuButton` | — | `Account and settings` | AXShowMenu, AXPress | 账号菜单 |

#### 会话条目（最常用）

- `identifier` 形如 `sidebar.conversation.c_<hash>`，其中 `c_` 后为会话 hash。
- `description` 是会话标题原文（注意：部分标题带尾部换行符）。
- 状态后缀会出现在 description 里：`, In progress`、`, Ready`。
- **动作**：`AXPress` 切换会话；`AXShowMenu` 打开右键菜单（重命名/删除等）。

> 实测：`AXPress` 切换会话不会抢焦点，且速度比模拟点击快约 10 倍。

### 3.3 输入区（composer）

输入框有两个 description 值，取决于会话状态：

| 场景 | description |
|---|---|
| 新会话 | `Ask Gemini` |
| 会话中（未在生成） | `What's next?` |
| Task 模式 | `Assign a task` |

| 角色 | identifier | description | 动作 | 说明 |
|---|---|---|---|---|
| `AXTextArea` | — | 上述三种之一 | AXShowMenu | **主输入框**，`AXValue` 可写 |
| `AXButton` | — | `Attach` | AXPress | 附件，⌘U |
| `AXButton` | — | `Share screen` | AXPress | 共享屏幕 |
| `AXButton` | `tab_stop_model_selector` | `<模型> <强度>, Choose model` | AXPress | 模型选择器 |
| `AXButton` | `mic_button` | `Use microphone (⌘D)` | AXPress | 语音输入 |
| `AXButton` | `stc_button` | `Speak to Window` | AXPress | 对窗口说话 |
| `AXButton` | `send_button` | `Submit` | AXPress | **发送按钮**（仅输入非空时出现） |
| `AXButton` | `stop_button` | `Stop response` | AXPress | **停止按钮**（仅生成中出现） |
| `AXGroup` | `chat-input-mode-toggle` | — | — | Chat/Task 切换容器 |

输入框的 `AXHelp` 为固定的空态提示：
`Enter your prompt for Gemini. Type @ for connectors, skills and more.`

### 3.4 Chat / Task 模式切换

容器 `AXGroup#chat-input-mode-toggle` 内含两个按钮：

| identifier | description | AXSelected |
|---|---|---|
| `chat-input-mode-ask` | `Chat` | 该属性**仅存在于当前选中项** |
| `chat-input-mode-assign` | `Task` | 同上 |

**可靠判据**：`chat-input-mode-ask` 有 `AXSelected` 属性 → 当前是 Chat 模式；`chat-input-mode-assign` 有 → Task 模式。

```swift
func currentMode(win: AXUIElement) -> String {
    // 有 AXSelected 属性的那个就是当前模式
    if findAttr(win, "AXSelected", id: "chat-input-mode-ask") { return "chat" }
    if findAttr(win, "AXSelected", id: "chat-input-mode-assign") { return "task" }
    return "unknown"
}
```

切换快捷键：`⌘.`（按钮 `AXHelp` 里写的是 "Switch to task"，文案不随状态变化，勿依赖）。

> **注意**：生成中（`stop_button` 存在）时该容器会消失，无法切换模式。必须先等生成完成。

### 3.5 模型选择器（popover）

点击 `#tab_stop_model_selector` 后弹出一个 `AXPopover`：

```
AXPopover
  AXGroup/AXHostingView
    AXButton D=[Auto, Adapts to your needs]
    AXButton D=[Everyday help, 4 Hydrogen]
    AXButton D=[Deeper analysis, 4 Neon]          (selected)
    AXButton D=[Code and complex work, 4 Carbon]
    AXButton D=[Thinking level] V=[Medium]
```

| 选项 | description 前缀 | 对应模型 |
|---|---|---|
| Auto | `Auto, Adapts to your needs` | 自动路由 |
| Everyday help | `Everyday help, 4 Hydrogen` | Gemini 4 Hydrogen（轻量） |
| Deeper analysis | `Deeper analysis, 4 Neon` | Gemini 4 Neon（深度分析） |
| Code and complex work | `Code and complex work, 4 Carbon` | Gemini 4 Carbon（代码/复杂） |

**当前模型判据**：该弹出项的 `AXSelected == true`。

**按钮上也会体现当前状态**：`description` 形如 `Neon Medium, Choose model`，即「模型 + 思考强度」。

### 3.6 思考强度（嵌套 popover）

在模型 popover 内点击 `Thinking level` 按钮，展开第二层 `AXPopover`：

```
AXPopover
  AXGroup/AXHostingView
    AXButton D=[Low, Fast and efficient]
    AXButton D=[Medium, Balanced depth]     (selected)
    AXButton D=[High, Extra thorough]
```

| 等级 | description | 按钮上显示 |
|---|---|---|
| Low | `Low, Fast and efficient` | — |
| Medium | `Medium, Balanced depth` | — |
| High | `High, Extra thorough` | — |

**当前强度判据**：`AXSelected == true`；也可从模型按钮 description 的第二段读取（`Neon Medium` → `Medium`）。

**注意**：思考强度等级与模型绑定。二进制中还存在 `APPLIED_THINKING_LEVEL_MINIMAL` / `XHIGH` / `MAX` 等枚举值，但当前版本 UI 只暴露三级。

### 3.7 转录区

| 角色 | identifier | 说明 |
|---|---|---|
| `AXScrollArea` | — | 转录滚动区 |
| `AXStaticText` | — | 消息正文 / 推理步骤，`AXValue` 为文本 |
| `AXHeading` | — | 用户提问、页头 |
| `AXUnknown` | `chat.turnNavigationScrubber` | 轮次导航，`AXValueDescription = "Turn N: <首行>"` |
| `AXColumn` | `ListColumn` | 布局列，无内容 |

#### 关键限制：转录区是虚拟化的

**实测对照**：同一时刻、同一会话

| 读取方式 | 结果 |
|---|---|
| 遍历 AX 树（不滚动） | 5 条唯一文本 / 352 字符 |
| 滚动后再读 | 23+ 条 |

结论：
1. AX 树只暴露**当前视口内**渲染的节点，不是完整历史。
2. 没有内置滚动逻辑时，读到的数量取决于窗口大小和滚动位置。
3. `chat.turnNavigationScrubber` 只携带当前视口的 `AXValueDescription`，且**没有时间戳字段**，无法按时间定位轮次。

#### 助手回复的可读性

- 回复正文以 `AXStaticText` 暴露，**可以完整读取**。
- 但推理过程（"Thinking it through" 展开的步骤）与正文混在同一 `AXStaticText` 序列中，需要额外启发式区分。
- 流式输出期间节点数量持续变化，可用「文本序列长度是否稳定」判断是否生成完毕。

### 3.8 消息操作

| 角色 | identifier | description | 说明 |
|---|---|---|---|
| `AXButton` | `thumb-up-unselected` | `Good response` | 点赞 |
| `AXButton` | `thumb-down-unselected` | `Bad response` | 点踩 |
| `AXButton` | `copy-button` | `Copy response` | 复制回复 |
| `AXButton` | — | `Regenerate` | 重新生成 |
| `AXButton` | — | `More actions` | 更多菜单 |

### 3.9 工具栏

| 角色 | identifier | description | 说明 |
|---|---|---|---|
| `AXButton` | `tempChat_button` | `Temporary chat` | 临时会话，⇧⌘N |
| `AXButton` | `collapse_button` | `Temporary chat` | 切换 mini chat，⌘\（description 疑似 bug） |
| `AXButton` | `codeModeSwitcherButton` | `Antigravity` | Antigravity 模式，⇧⌘A |

---

## 4. 常见操作的可靠实现

### 4.1 发送消息（不抢焦点）

```swift
// 1. 找输入框（description 三种之一）
func findComposer(_ win: AXUIElement) -> AXUIElement? {
    // 匹配 AXTextArea 且 description ∈ {Ask Gemini, What's next?, Assign a task}
}

// 2. 直接写值 —— 不要看 AXEnabled
AXUIElementSetAttributeValue(composer, kAXValueAttribute as CFString, text as CFTypeRef)

// 3. 等 send_button 出现并 enabled（约 0.6–1.0s，React 状态同步）
// 4. 轮询 AXEnabled 后 AXPress
```

**为什么必须轮询**：写完 `AXValue` 后 React 需要一次渲染周期才能把 `send_button` 从 disabled 置为 enabled。过早 press 会静默失败。

### 4.2 切换会话

```swift
// 按标题或 id 精确找，然后 AXPress
let target = find(win, id: "sidebar.conversation.c_<hash>")
AXUIElementPerformAction(target, kAXPressAction as CFString)
```

### 4.3 重试策略

`AXPress` 偶发返回 `AXErrorCannotComplete (-25205)`。用指数退避：

```swift
func pressWithRetry(_ el: AXUIElement, attempts: Int = 3) -> AXError {
    var delay: useconds_t = 150
    for i in 0..<attempts {
        let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if err == .success { return err }
        if err != .cannotComplete || i == attempts - 1 { return err }
        usleep(delay * 1000)
        delay *= 2
    }
    return .failure
}
```

### 4.4 判定「是否仍在生成」

```swift
let generating = find(win, id: "stop_button") != nil
```

这是最可靠的判据（比观察文本变化稳定）。

---

## 5. 已连接文件夹（Connected Folder）

这是一个容易踩坑的独立机制，**不走 NSOpenPanel**。

### 5.1 存储位置

```
~/Library/Preferences/com.google.GeminiMacOS.plist
  └── <userN>_connected_folders_bookmarks : { UUID -> Data }
```

`<userN>` 为账号目录（`user1` / `user2` / `user3`），活跃账号可从
`~/Library/Application Support/com.google.GeminiMacOS/Data/userN/auth` 的 mtime 判断。

### 5.2 添加文件夹

```swift
let url = URL(fileURLWithPath: path)
let bd = try url.bookmarkData(options: [.withSecurityScope],
                              includingResourceValuesForKeys: nil, relativeTo: nil)
// 写入 plist 的 <userN>_connected_folders_bookmarks 字典
```

- bookmark 二进制以 `book` 魔数开头（`62 6f 6f 6b`）。
- 写入后必须 `killall cfprefsd` 使缓存失效。
- 读取验证：`URL(resolvingBookmarkData:options:[.withoutUI],...)` 应能解出正确路径。

### 5.3 已知异常行为

**实测**：bookmark 缺失时，Task 会话对目标目录的**读写仍可能成功**，但模型会在回复里声称「沙箱阻止访问，请连接文件夹」。

也就是说：**模型对自身权限的自我判断不可信**。判断是否真的有权限，应该直接看文件系统的实际写入结果，而不是相信模型的报告。

---

## 6. 限制与风险

| 项目 | 说明 |
|---|---|
| UI 改版 | `identifier` 是最稳定的锚点；`description` 文案会随版本变化 |
| 转录虚拟化 | 只能读到视口内节点，无法一次拿到完整历史 |
| 推理/正文混杂 | 推理步骤与正文同为 `AXStaticText`，需启发式区分 |
| 无时间戳 | `chat.turnNavigationScrubber` 只有 `Turn N: <首行>` |
| 模式切换限制 | 生成中模式切换容器消失 |
| 焦点风险 | 只用 AX API；任何 `activate()` 都会抢焦点 |
| 权限自述不可信 | 模型可能误报无权限（见 5.3） |

---

## 7. 附录：完整控件清单（JSON）

运行 `./axprobe controls --json > docs/controls.json` 生成。
该文件包含每个控件的全部 AX 属性、动作、可写性、选中状态。

---

## 8. 版本记录

| 日期 | 版本 | 变更 |
|---|---|---|
| 2026-12-14 | 1.153.4.1690 | 首次完整探测，104 个控件 |
