// Messaging.swift — 输入注入、提交、生成等待（waitIdle）与虚拟化转录读取
//
// 关键约束：
// 1. 转录区由 WKWebView 虚拟化渲染，readVisible/readTurns 仅返回当前视口内节点（partial: true）。
// 2. 通过按 AXRow 分块的 turnCursor + --since 实现增量读取与游标丢失检测（cursor_lost）。
// 3. 折叠态思考区在 AX 树中不含步骤文本，--expand-thinking 会临时展开读取后还原折叠状态。
// 4. waitIdle 以 stop_button 消失 + 防抖判定生成结束，轮询休眠期间释放 ax.lock。

import Cocoa
import ApplicationServices

// MARK: - 发送 / 读取

func isGenerating() -> Bool {
    byID(C.stopButton) != nil
}

@discardableResult
func inject(_ text: String) -> Bool {
    let written: AXUIElement? = withAXLock(action: "inject") {
        guard let c = composer() else { return nil }
        guard AXUIElementSetAttributeValue(c, kAXValueAttribute as CFString, text as CFTypeRef) == .success else { return nil }
        return c
    }
    guard let c = written else { return false }
    usleep(700_000)
    return withAXLock(action: "inject") { axStr(c, kAXValueAttribute) == text }
}

/// 等待 send_button 出现且 enabled，然后点击。返回是否真的发出。
@discardableResult
func submit(timeout: Double = 10) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let pressed: AXUIElement? = withAXLock(action: "submit") {
            if let sb = byID(C.sendButton), axEnabled(sb) {
                _ = press(sb)
                return sb
            }
            return nil
        }
        if let sb = pressed {
            usleep(1_200_000)
            // 验证：composer 应被清空，或 stop_button 出现
            return withAXLock(action: "submit") {
                let cleared = axStr(composer() ?? sb, kAXValueAttribute).isEmpty
                return cleared || isGenerating() || byID(C.sendButton) == nil
            }
        }
        usleep(250_000)
    }
    return false
}

/// 一条对话轮次（按 AXRow 分块）
struct Turn {
    var role: String          // "user" | "assistant"
    var text: String          // 正文（用户输入或助手回复）
    var summary: String       // 助手的简短摘要（AXHeading 里的标题）；用户行为空
    var thinking: [String]    // 思考步骤（如果该行有可展开的思考区）
    var thinkingCollapsed: Bool = false  // 该行存在折叠态思考按钮（未展开时 AX 树无步骤文本）
}

/// 定位转录容器（含 AXRow 的最内层 AXGroup）
func findTranscriptContainer() -> AXUIElement? {
    guard let w = axMainPane() else { return nil }
    var tx: AXUIElement?
    func findTx(_ el: AXUIElement, _ d: Int) {
        if d > 14 || tx != nil { return }
        for c in axChildren(el) where axStr(c, kAXRoleAttribute) == "AXRow" { tx = el; return }
        for c in axChildren(el) { findTx(c, d + 1) }
    }
    findTx(w, 0)
    return tx ?? findTranscriptFallback(w)
}

/// 读取转录区并按轮次分块。
///
/// AX 结构（实测）：
///   AXRow → AXCell → AXGroup
///     ├─ AXHeading        用户输入（无正文时）；或助手摘要（有正文时）
///     ├─ AXStaticText     助手正文 / 用户行的正文
///     └─ AXButton(v=Collapsed|Expanded) + 兄弟 AXGroup(AXStaticText...)   思考步骤
func readTurns(dedup: Bool = true, maxDepth: Int = 24, maxNodes: Int = 1500) -> [Turn] {
    withAXLock(action: "read") {
        guard let container = findTranscriptContainer() else { return [] }

        var turns: [Turn] = []
        var visited = 0

        for row in axChildren(container) where axStr(row, kAXRoleAttribute) == "AXRow" {
            var heading = ""
            var bodyParts: [String] = []
            var thinking: [String] = []
            var seenThinkingBtn = false
            var hasCollapsedThinking = false
            // 去重只在本 row 内生效：跨 row 的相同文本是不同轮次（例如连续两次都回复 "OK"）
            var rowSeen = Set<String>()

            func walkContent(_ el: AXUIElement, _ d: Int) {
                if d > 8 || visited > maxNodes { return }
                visited += 1
                let role = axStr(el, kAXRoleAttribute)
                if role == "AXHeading" {
                    let v = axStr(el, kAXDescriptionAttribute)
                    if !v.isEmpty { heading = v }
                    return
                }
                if role == "AXStaticText" {
                    let v = axStr(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                    if v.isEmpty || v.hasPrefix("Gemini is AI") { return }
                    if dedup && rowSeen.contains(v) { return }
                    rowSeen.insert(v)
                    bodyParts.append(v)
                    return
                }
                if role == "AXButton" {
                    let v = axStr(el, kAXValueAttribute)
                    if v == "Collapsed" || v == "Expanded" {
                        if !seenThinkingBtn { seenThinkingBtn = true }
                        if v == "Collapsed" { hasCollapsedThinking = true }
                        return
                    }
                    // 含代码块/结构化内容的长回复：正文被塞进一个
                    // AXButton#code-widget-download-button-... 的 AXValue 里，
                    // 而不是 AXStaticText。必须把它当正文收集。
                    let bid = axStr(el, kAXIdentifierAttribute)
                    if bid.hasPrefix("code-widget-download-button") && v.count > 0 {
                        let body = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !body.isEmpty, !(dedup && rowSeen.contains(body)) {
                            rowSeen.insert(body)
                            bodyParts.append(body)
                        }
                    }
                    return
                }
                if role == "AXGroup" && seenThinkingBtn {
                    // 思考步骤容器：跟在思考按钮之后的兄弟 Group，内部多层嵌套。
                    // 结构判定（不要依赖 bodyParts 是否为空——含代码块的长回复
                    // 会先被收成正文，那样会把思考步骤整段漏掉）：
                    //   子树里有 AXStaticText，且没有 AXButton（动作按钮组不算）。
                    var found: [String] = []
                    var hasButton = false
                    func collect(_ e: AXUIElement, _ dd: Int) {
                        if dd > 8 { return }
                        let r = axStr(e, kAXRoleAttribute)
                        if r == "AXButton" { hasButton = true; return }
                        if r == "AXStaticText" {
                            let v = axStr(e, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !v.isEmpty { found.append(v) }
                        }
                        for cc in axChildren(e) { collect(cc, dd + 1) }
                    }
                    collect(el, 0)
                    if !found.isEmpty && !hasButton {
                        thinking.append(contentsOf: found)
                        return
                    }
                }
                for c in axChildren(el) { walkContent(c, d + 1) }
            }
            walkContent(row, 0)

            // 分类
            let body = bodyParts.joined(separator: "\n")
            switch true {
            case !thinking.isEmpty:
                // 有思考步骤 -> 一定是助手行
                turns.append(Turn(role: "assistant", text: body, summary: heading, thinking: thinking, thinkingCollapsed: false))
            case body.isEmpty && !heading.isEmpty:
                // 只有 heading 没有正文 -> 若有折叠思考按钮仍为助手行，否则用户输入
                if hasCollapsedThinking {
                    turns.append(Turn(role: "assistant", text: "", summary: heading, thinking: [], thinkingCollapsed: true))
                } else {
                    turns.append(Turn(role: "user", text: heading, summary: "", thinking: []))
                }
            case !body.isEmpty && heading == body:
                // 用户输入同时出现在 heading 和正文里
                turns.append(Turn(role: "user", text: body, summary: "", thinking: []))
            case !body.isEmpty:
                // 助手回复（heading 是简短摘要）
                turns.append(Turn(role: "assistant", text: body, summary: heading, thinking: [], thinkingCollapsed: hasCollapsedThinking))
            default:
                break
            }
        }
        return turns
    }
}

/// 显式展开目标行的折叠思考按钮 → 读取 → 还原折叠态（调用方需先持 session.lock）。
/// 限制最多展开 maxExpand 个按钮以控制延迟与布局抖动。
func readTurnsWithExpand(limit: Int, maxExpand: Int = 6) -> [Turn] {
    let collapsedButtons: [AXUIElement] = withAXLock(action: "read") {
        guard let container = findTranscriptContainer() else { return [] }
        var rows = axChildren(container).filter { axStr($0, kAXRoleAttribute) == "AXRow" }
        if limit > 0, rows.count > limit { rows = Array(rows.suffix(limit)) }
        var btns: [AXUIElement] = []
        for row in rows {
            func findCollapsed(_ el: AXUIElement, _ d: Int) {
                if d > 8 || btns.count >= maxExpand { return }
                if axStr(el, kAXRoleAttribute) == "AXButton", axStr(el, kAXValueAttribute) == "Collapsed" {
                    btns.append(el)
                    return
                }
                for c in axChildren(el) { findCollapsed(c, d + 1) }
            }
            findCollapsed(row, 0)
        }
        return btns
    }

    var expanded: [AXUIElement] = []
    for btn in collapsedButtons {
        let ok: Bool = withAXLock(action: "read") {
            _ = press(btn, attempts: 2)
            return true
        }
        if ok { expanded.append(btn) }
        usleep(180_000)
    }
    if !expanded.isEmpty {
        usleep(350_000) // 等 WKWebView 渲染展开后的思考步骤节点
    }

    let turns = readTurns()

    // 尽力还原我们展开过的按钮，避免在用户窗口留下大片展开的思考区
    for btn in expanded.reversed() {
        withAXLock(action: "read") {
            if axStr(btn, kAXValueAttribute) == "Expanded" {
                _ = press(btn, attempts: 1)
            }
        }
        usleep(100_000)
    }
    return turns
}

/// 退化路径：找不到 AXRow 时返回 nil，由调用方回退到扁平文本
func findTranscriptFallback(_ w: AXUIElement) -> AXUIElement? { nil }

/// 跨进程确定性 64-bit FNV-1a 哈希（Swift Hasher 每次进程启动随机加盐，不可用作游标）
func fnv1a64(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 {
        h ^= UInt64(b)
        h &*= 0x100000001b3
    }
    return String(format: "%016llx", h)
}

func turnCursor(_ t: Turn) -> String {
    fnv1a64(t.role + "\u{0}" + t.text)
}

/// 按内容指纹游标切分出新增 turns；若视口滚动导致锚点丢失，返回全量可见 turns 并标 cursorLost=true
func applySince(_ turns: [Turn], since: String?) -> (turns: [Turn], cursorLost: Bool) {
    guard let anchor = since?.trimmingCharacters(in: .whitespacesAndNewlines), !anchor.isEmpty else {
        return (turns, false)
    }
    if let idx = turns.lastIndex(where: { turnCursor($0) == anchor }) {
        return (Array(turns.dropFirst(idx + 1)), false)
    }
    return (turns, true)
}

/// 尾部保留截断（聊天场景最新内容在末尾）
func truncateTail(_ s: String, maxChars: Int) -> (text: String, truncated: Bool, totalChars: Int) {
    let total = s.count
    guard maxChars > 0, total > maxChars else { return (s, false, total) }
    let tail = String(s.suffix(maxChars))
    return ("…[truncated]\n" + tail, true, total)
}

func capThinkingSteps(_ steps: [String], stepMaxChars: Int = 300) -> [String] {
    steps.map { s in
        if s.count <= stepMaxChars { return s }
        return String(s.prefix(stepMaxChars)) + "…"
    }
}

/// 枚举所有运行中的 Gemini.app 实例（按 PID 升序稳定排序）
func runningGeminiApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications
        .filter { $0.bundleIdentifier == C.bundleID }
        .sorted { $0.processIdentifier < $1.processIdentifier }
}

/// 启动一个新的独立 Gemini.app 实例（不抢前台焦点）
func spawnGeminiInstance() -> (pid: Int32?, error: String?) {
    let appURL = URL(fileURLWithPath: C.defaultAppPath)
    guard FileManager.default.fileExists(atPath: appURL.path) else {
        return (nil, "Gemini.app not found at \(C.defaultAppPath)")
    }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.createsNewApplicationInstance = true
    cfg.activates = false
    let sem = DispatchSemaphore(value: 0)
    var spawnedPID: Int32?
    var errMsg: String?
    NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, err in
        if let err = err { errMsg = err.localizedDescription }
        spawnedPID = app?.processIdentifier
        sem.signal()
    }
    if sem.wait(timeout: .now() + 10.0) == .timedOut {
        return (nil, "timeout spawning new Gemini.app instance")
    }
    if let e = errMsg { return (nil, e) }
    usleep(1_000_000)
    return (spawnedPID, nil)
}

/// 把 turns 渲染为 Markdown 分块
func turnsToMarkdown(_ turns: [Turn]) -> String {
    var out: [String] = []
    for t in turns {
        if t.role == "user" {
            out.append("### User\n\n" + t.text)
        } else {
            var block = "### Assistant\n"
            if !t.thinking.isEmpty {
                block += "\n<details><summary>Thinking (\(t.thinking.count) steps)</summary>\n\n"
                block += t.thinking.map { "- " + $0 }.joined(separator: "\n")
                block += "\n</details>\n"
            }
            if !t.text.isEmpty {
                block += "\n" + t.text
            }
            out.append(block)
        }
    }
    return out.joined(separator: "\n\n---\n\n")
}

/// 读取转录区可见文本。
/// 注意：主内容区是 WKWebView，节点多且个别节点会让 AX 调用阻塞，
/// 因此限制深度与访问节点数，超限即返回已收集的部分。
func readVisible(dedup: Bool = true, maxDepth: Int = 24, maxNodes: Int = 1200) -> [String] {
    withAXLock(action: "read") {
        guard let w = axMainPane() else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        var visited = 0
        func walk(_ el: AXUIElement, _ d: Int) {
            if d > maxDepth || visited >= maxNodes { return }
            visited += 1
            let role = axStr(el, kAXRoleAttribute)
            if role == "AXStaticText" {
                let v = axStr(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty, !v.hasPrefix("Gemini is AI"), !(dedup && seen.contains(v)) {
                    seen.insert(v)
                    out.append(v)
                }
            }
            for c in axChildren(el) { walk(c, d + 1) }
        }
        walk(w, 0)
        return out
    }
}

/// 轮询直到生成结束；sleep 期间释放 ax.lock，保证外部 state/list 随时秒回。
func waitIdle(timeout: Double = 300, action: String = "ask") -> Bool {
    let start = Date()
    var idleTicks = 0
    while Date().timeIntervalSince(start) < timeout {
        let generating = withAXLock(action: action) { isGenerating() }
        if generating {
            idleTicks = 0
        } else {
            idleTicks += 1
            // 连续两次确认不在生成，再给渲染留时间（sleep 不持 ax.lock）
            if idleTicks >= 2 {
                usleep(1_500_000)
                let stillGenerating = withAXLock(action: action) { isGenerating() }
                if !stillGenerating { return true }
                idleTicks = 0
            }
        }
        usleep(900_000)
    }
    return false
}


/// 读取当前会话的轮次数（来自 chat.turnNavigationScrubber 的 description）
func currentTurnCount() -> Int {
    guard let w = axWindow(),
          let sc = findBounded(w, 0, 30, 3000, { axStr($0, kAXIdentifierAttribute) == "chat.turnNavigationScrubber" })
    else { return -1 }
    let d = axStr(sc, kAXDescriptionAttribute)
    return d.split(separator: " ").compactMap { Int($0) }.first ?? -1
}
