// gemini-ax — 无焦点驱动 Gemini 桌面客户端的命令行工具
//
// 设计原则
//   1. 全程不抢焦点：只用 AXUIElement 读写，绝不调用 activate()
//   2. 返回值不可信：AXPress 可能报错但已成功，也可能成功但没做事 —— 一律回读状态验证
//   3. 根节点顺序：kAXMainWindow -> kAXWindows -> AXChildren
//      （实测 AXWindows 常返回空数组，kAXMainWindow 才是稳定的）
//   4. 必须设置 messaging timeout，否则大树上静默丢子树

import Cocoa
import ApplicationServices

// MARK: - 常量

enum C {
    static let bundleID = "com.google.GeminiMacOS"
    static let defaultAppPath = "/Applications/Gemini.app"
    static let axTimeout: Float = 8.0
    // 界面元素
    static let sendButton = "send_button"
    static let stopButton = "stop_button"
    static let modelSelector = "tab_stop_model_selector"
    static let modeAsk = "chat-input-mode-ask"
    static let modeAssign = "chat-input-mode-assign"
    static let convPrefix = "sidebar.conversation.c_"
}

// MARK: - 输出

struct Out {
    var ok: Bool = false
    var action: String = ""
    var error: String?
    var conversation: String?
    var text: String?
    var messages: [String]?
    var conversations: [[String: String]]?
    var model: String?
    var thinking: String?
    var mode: String?
    var generating: Bool?
    var elapsedSec: Double?
    var convID: String?

    func emit() -> Never {
        var parts: [String] = []
        parts.append("\"ok\":\(ok)")
        parts.append("\"action\":\"\(jsonEscape(action))\"")
        if let e = error { parts.append("\"error\":\"\(jsonEscape(e))\"") }
        if let c = conversation { parts.append("\"conversation\":\"\(jsonEscape(c))\"") }
        if let t = text { parts.append("\"text\":\"\(jsonEscape(t))\"") }
        if let m = messages {
            parts.append("\"messages\":[\(m.map { "\"\(jsonEscape($0))\"" }.joined(separator: ","))]")
        }
        if let cs = conversations {
            let rows = cs.map { d in
                "{" + d.map { "\"\(jsonEscape($0.key))\":\"\(jsonEscape($0.value))\"" }.joined(separator: ",") + "}"
            }
            parts.append("\"conversations\":[\(rows.joined(separator: ","))]")
        }
        if let m = model { parts.append("\"model\":\"\(jsonEscape(m))\"") }
        if let t = thinking { parts.append("\"thinking\":\"\(jsonEscape(t))\"") }
        if let m = mode { parts.append("\"mode\":\"\(jsonEscape(m))\"") }
        if let g = generating { parts.append("\"generating\":\(g)") }
        if let e = elapsedSec { parts.append(String(format: "\"elapsed_sec\":%.2f", e)) }
        if let c = convID { parts.append("\"conv_id\":\"\(jsonEscape(c))\"") }
        print("{" + parts.joined(separator: ",") + "}")
        fflush(stdout)
        exit(ok ? 0 : 1)
    }
}

func jsonEscape(_ s: String) -> String {
    var r = ""
    for u in s.unicodeScalars {
        switch u {
        case "\"": r += "\\\""
        case "\\": r += "\\\\"
        case "\n": r += "\\n"
        case "\r": r += "\\r"
        case "\t": r += "\\t"
        default:
            if u.value < 0x20 { r += String(format: "\\u%04x", u.value) } else { r.unicodeScalars.append(u) }
        }
    }
    return r
}

// MARK: - AX 基础

var axApp: AXUIElement!
var axPID: pid_t = 0

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
    return v as AnyObject?
}

func axStr(_ el: AXUIElement, _ name: String) -> String {
    (axAttr(el, name) as? String) ?? ""
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    if let a = axAttr(el, kAXChildrenAttribute) as? [AXUIElement], !a.isEmpty { return a }
    if let a = axAttr(el, "AXVisibleChildren") as? [AXUIElement], !a.isEmpty { return a }
    return []
}

func axActions(_ el: AXUIElement) -> [String] {
    var n: CFArray?
    guard AXUIElementCopyActionNames(el, &n) == .success else { return [] }
    return (n as? [String]) ?? []
}

func axEnabled(_ el: AXUIElement?) -> Bool {
    guard let e = el else { return false }
    return (axAttr(e, kAXEnabledAttribute) as? NSNumber)?.boolValue ?? false
}

func axValueSettable(_ el: AXUIElement) -> Bool {
    var s: DarwinBoolean = false
    guard AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &s) == .success else { return false }
    return s.boolValue
}

/// 稳定的窗口根节点：kAXMainWindow 优先
func axWindow() -> AXUIElement? {
    if let w = axAttr(axApp, kAXMainWindowAttribute) as! AXUIElement? { return w }
    if let ws = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement], let w = ws.first { return w }
    if let w = axAttr(axApp, kAXFocusedWindowAttribute) as! AXUIElement? { return w }
    return axChildren(axApp).first { axStr($0, kAXRoleAttribute) == "AXWindow" }
}

/// 主内容区根：AXSplitGroup 的最后一个 child。
/// 跳过侧栏是性能关键 —— 侧栏 85 个会话行会让整树遍历从 0.1s 涨到 29s。
func axMainPane() -> AXUIElement? {
    guard let w = axWindow() else { return nil }
    if let split = findShallow(w, maxDepth: 6, { axStr($0, kAXRoleAttribute) == "AXSplitGroup" }) {
        let panes = axChildren(split)
        if let last = panes.last { return last }
    }
    return w
}

/// Popover 挂在窗口层，不一定在主内容区
/// 打开 popover 后轮询查找（渲染有延迟）
func waitPopover(timeout: Double = 4) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let w = axWindow(),
           let p = findBounded(w, 0, 30, 3000, { axStr($0, kAXRoleAttribute) == "AXPopover" }) {
            return p
        }
        usleep(250_000)
    }
    return nil
}

/// 点开模型选择器并返回 popover。
/// AXPress 返回值不可信：可能报 -25205 但成功，也可能报 0 但没张开。
/// 因此按「回读验证」的方式重试。
func openAndWaitPopover() -> AXUIElement? {
    for attempt in 0..<3 {
        guard let m = byID(C.modelSelector) else { return nil }
        _ = AXUIElementPerformAction(m, kAXPressAction as CFString)
        if let p = waitPopover(timeout: attempt == 0 ? 2.5 : 3.5) { return p }
        // 没张开，可能被上次的 popover 挡着，先取消再重试
        dismissPopovers()
        usleep(400_000)
    }
    return nil
}

func findPopover() -> AXUIElement? {
    guard let w = axWindow() else { return nil }
    return findBounded(w, 0, 30, 3000) { axStr($0, kAXRoleAttribute) == "AXPopover" }
}

/// popover 内的按钮（有界，避免深陷）
func popoverButtons(_ pop: AXUIElement) -> [AXUIElement] {
    findAll(pop, depth: 0, { axStr($0, kAXRoleAttribute) == "AXButton" })
}

/// New chat 在侧栏头部，不在主内容区
func newChatButton() -> AXUIElement? {
    guard let sb = axSidebar() else { return nil }
    return findFirst(sb, depth: 0) { el in
        axStr(el, kAXRoleAttribute) == "AXButton"
            && axStr(el, kAXDescriptionAttribute) == "New chat"
            && axStr(el, kAXIdentifierAttribute).isEmpty
    }
}

/// 侧栏根：直接定位 AXOutline（Sidebar）。
/// 注意：不要用 pane[0]——那样外层 Group 会引入无关节点与深度消耗。
func axSidebar() -> AXUIElement? {
    guard let w = axWindow() else { return nil }
    // 先取 SplitGroup 的第一个 pane（侧栏），再在其中找 AXOutline。
    // 直接全窗口浅搜会命中主内容区的其他 outline 或超时。
    if let split = findShallow(w, maxDepth: 6, { axStr($0, kAXRoleAttribute) == "AXSplitGroup" }),
       let pane = axChildren(split).first,
       let outline = findBounded(pane, 0, 20, 800, { el in
           axStr(el, kAXRoleAttribute) == "AXOutline"
               && axStr(el, kAXDescriptionAttribute) == "Sidebar"
       }) {
        return outline
    }
    return w
}

func findAll(_ el: AXUIElement, depth: Int = 0, _ pred: (AXUIElement) -> Bool) -> [AXUIElement] {
    if depth > 40 { return [] }
    var out: [AXUIElement] = []
    if pred(el) { out.append(el) }
    for c in axChildren(el) { out.append(contentsOf: findAll(c, depth: depth + 1, pred)) }
    return out
}

func findFirst(_ el: AXUIElement, depth: Int = 0, _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > 40 { return nil }
    if pred(el) { return el }
    for c in axChildren(el) {
        if let f = findFirst(c, depth: depth + 1, pred) { return f }
    }
    return nil
}

/// 带节点数上限的深度优先查找（用于 WKWebView 区域，防止卡死）
func findBounded(_ el: AXUIElement, _ depth: Int, _ maxDepth: Int, _ maxNodes: Int,
                 _ visited: inout Int, _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > maxDepth || visited >= maxNodes { return nil }
    visited += 1
    if pred(el) { return el }
    for c in axChildren(el) {
        if let f = findBounded(c, depth + 1, maxDepth, maxNodes, &visited, pred) { return f }
    }
    return nil
}

func findBounded(_ el: AXUIElement, _ depth: Int, _ maxDepth: Int, _ maxNodes: Int,
                 _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
    var v = 0
    return findBounded(el, depth, maxDepth, maxNodes, &v, pred)
}

/// 浅层搜索，用于高频轮询
func findShallow(_ el: AXUIElement, depth: Int = 0, maxDepth: Int = 14,
                 _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
    if depth > maxDepth { return nil }
    if pred(el) { return el }
    for c in axChildren(el) {
        if let f = findShallow(c, depth: depth + 1, maxDepth: maxDepth, pred) { return f }
    }
    return nil
}

/// 在主内容区按 identifier 查找（避开侧栏）
func byID(_ id: String) -> AXUIElement? {
    guard let p = axMainPane() else { return nil }
    return findBounded(p, 0, 60, 1500) { axStr($0, kAXIdentifierAttribute) == id }
}

func composer() -> AXUIElement? {
    guard let p = axMainPane() else { return nil }
    return findBounded(p, 0, 60, 1500) { el in
        axStr(el, kAXRoleAttribute) == "AXTextArea" && axValueSettable(el)
    }
}

/// AXPress + 指数退避。返回值不可信，调用方需自行回读验证。
@discardableResult
func press(_ el: AXUIElement, attempts: Int = 3) -> Bool {
    var delay: useconds_t = 120
    for i in 0..<attempts {
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
        if i == attempts - 1 { break }
        usleep(delay * 1000)
        delay *= 2
    }
    return false
}

/// 把焦点放到 Gemini 但不切换前台（activateAllWindows 在部分版本会抢前台，慎用）
func ensureAccessible() {
    // 不调用 activate。若 AX 树不可见，仅记录。
}

// MARK: - 会话

/// 列出侧栏里的全部会话。
/// 实测 AXOutline 一次就带出全部行（约 90 行 / 77 个会话），不依赖滚动。
func listConversations() -> [(id: String, title: String)] {
    guard let w = axSidebar() else { return [] }
    var seen = Set<String>()
    var out: [(String, String)] = []
    for row in axChildren(w) {
        // row -> cell -> button
        for c in axChildren(row) {
            for btn in axChildren(c) where axStr(btn, kAXRoleAttribute) == "AXButton" {
                let id = axStr(btn, kAXIdentifierAttribute)
                guard id.hasPrefix(C.convPrefix), !seen.contains(id) else { continue }
                seen.insert(id)
                var t = axStr(btn, kAXDescriptionAttribute)
                t = t.replacingOccurrences(of: ", In progress", with: "")
                     .replacingOccurrences(of: ", Ready", with: "")
                     .trimmingCharacters(in: .whitespacesAndNewlines)
                out.append((id, t))
            }
        }
    }
    return out
}

func matchConversation(_ query: String) -> (id: String, title: String)? {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return nil }
    let all = listConversations()
    if let exact = all.first(where: { $0.id == q || $0.id == C.convPrefix + q }) { return exact }
    let low = q.lowercased()
    if let t = all.first(where: { $0.title.lowercased() == low }) { return t }
    return all.first { $0.title.lowercased().contains(low) }
}

@discardableResult
func switchConversation(_ query: String) -> Bool {
    guard let target = matchConversation(query) else { return false }
    guard let w = axSidebar(),
          let btn = findFirst(w, depth: 0, { axStr($0, kAXIdentifierAttribute) == target.id }) else { return false }
    _ = press(btn)
    usleep(1_500_000)
    return true
}

/// 通过侧栏右键菜单删除会话。
///
/// 实测限制：Delete 菜单项的 AXPress/AXPick 会返回 success 但不触发动作，
/// 只有真实鼠标点击才可靠，而菜单项在 AX 中的 frame 是无效坐标 (0,1080,0,0)。
/// 因此本函数只能尝试一次，并在失败时给出明确指引，不做无意义的重试。
@discardableResult
func deleteConversation(_ query: String, skipConfirm: Bool) -> (ok: Bool, error: String?) {
    guard let target = matchConversation(query) else {
        return (false, "conversation not found: \(query)")
    }
    guard let sb = axSidebar(),
          let btn = findFirst(sb, depth: 0, { axStr($0, kAXIdentifierAttribute) == target.id }) else {
        return (false, "sidebar button not found for \(target.title)")
    }

    _ = AXUIElementPerformAction(btn, "AXShowMenu" as CFString)

    // 菜单挂在 app 根，存活很短，密集轮询
    var del: AXUIElement?
    var seen: [String] = []
    for _ in 0..<12 {
        usleep(200_000)
        let items = findAll(axApp, depth: 0, { el in axStr(el, kAXRoleAttribute) == "AXMenuItem" })
        for m in items {
            let t = axStr(m, kAXTitleAttribute)
            if !t.isEmpty && !seen.contains(t) { seen.append(t) }
            if t == "Delete" && del == nil { del = m }
        }
        if del != nil { break }
    }
    guard let item = del else {
        dismissMenus()
        return (false, "Delete menu item not found (saw: \(seen.prefix(20).joined(separator: ", ")))")
    }

    // 两种动作都试（历史上偶发生效）
    _ = AXUIElementPerformAction(item, "AXPick" as CFString)
    usleep(120_000)
    _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
    usleep(1_200_000)

    // 若有二次确认框，尝试点掉（按钮在 app 级，identifier 形如 action-button-N）
    if !skipConfirm {
        if let cb = findBounded(axApp, 0, 25, 2000, { el in
            axStr(el, kAXRoleAttribute) == "AXButton" && axStr(el, kAXDescriptionAttribute) == "Delete"
        }) {
            _ = AXUIElementPerformAction(cb, kAXPressAction as CFString)
            usleep(1_500_000)
        }
    }

    // 回读验证
    usleep(1_000_000)
    guard let sb2 = axSidebar() else { return (false, "sidebar gone") }
    let still = findFirst(sb2, depth: 0, { axStr($0, kAXIdentifierAttribute) == target.id }) != nil
    if still {
        dismissMenus()
        return (false, "delete did not take effect. Gemini's Delete menu item does not respond to AX actions; delete manually from the sidebar (right-click → Delete).")
    }
    return (true, nil)
}

/// 关闭所有打开的菜单/弹窗
func dismissMenus() {
    guard let w = axWindow() else { return }
    for m in findAll(w, depth: 0, { axStr($0, kAXRoleAttribute) == "AXMenu" }) {
        _ = AXUIElementPerformAction(m, "AXCancel" as CFString)
        usleep(250_000)
    }
    dismissPopovers()
}

// MARK: - 模式 / 模型 / 思考强度

func currentMode() -> String {
    if let a = byID(C.modeAsk), axAttr(a, "AXSelected") != nil { return "chat" }
    if let b = byID(C.modeAssign), axAttr(b, "AXSelected") != nil { return "task" }
    // 退化判据：composer 的 description
    if let c = composer() {
        let d = axStr(c, kAXDescriptionAttribute)
        if d.contains("Assign a task") { return "task" }
        if d.contains("What's next") || d.contains("Ask Gemini") { return "chat" }
    }
    return "unknown"
}

@discardableResult
func setMode(_ mode: String) -> Bool {
    let want = mode.lowercased()
    if currentMode() == want { return true }
    let id = want == "task" ? C.modeAssign : C.modeAsk
    guard let b = byID(id) else { return false }
    _ = press(b)
    usleep(1_500_000)
    return currentMode() == want
}

func currentModel() -> String {
    guard let m = byID(C.modelSelector) else { return "" }
    return axStr(m, kAXDescriptionAttribute)
}

/// 点击模型选择器，返回 popover 里的按钮标签
func openModelPopover() -> [String] {
    guard let pop = openAndWaitPopover() else { return [] }
    return popoverButtons(pop).map { axStr($0, kAXDescriptionAttribute) }
}

func dismissPopovers() {
    guard let w = axWindow() else { return }
    for pop in findAll(w, depth: 0, { axStr($0, kAXRoleAttribute) == "AXPopover" }) {
        _ = AXUIElementPerformAction(pop, "AXCancel" as CFString)
        usleep(300_000)
    }
}

@discardableResult
func setModel(_ query: String) -> Bool {
    let q = query.lowercased()
    guard let m = byID(C.modelSelector) else { return false }
    let before = axStr(m, kAXDescriptionAttribute)
    // 已经是目标模型则直接成功（也补记映射）
    if before.lowercased().contains(q) {
        saveConvModel(convID: currentConvID(), model: before)
        return true
    }
    guard let pop = openAndWaitPopover() else { return false }
    let buttons = popoverButtons(pop).filter { el in
        let d = axStr(el, kAXDescriptionAttribute)
        return !d.isEmpty && !d.hasPrefix("Thinking level")
    }
    guard let target = buttons.first(where: { axStr($0, kAXDescriptionAttribute).lowercased().contains(q) }) else {
        dismissPopovers()
        return false
    }
    _ = press(target)
    usleep(2_000_000)
    dismissPopovers()
    // AXPress 返回值不可信，回读模型名判断
    guard let m2 = byID(C.modelSelector) else { return false }
    let after = axStr(m2, kAXDescriptionAttribute)
    let ok = !after.isEmpty && after != before
    if ok { saveConvModel(convID: currentConvID(), model: after) }
    return ok
}

/// 思考强度：模型 popover -> "Thinking level" -> 二级 popover
@discardableResult
func setThinking(_ level: String) -> Bool {
    let q = level.lowercased()
    if currentThinking().lowercased() == q { return true }
    guard openAndWaitPopover() != nil else { return false }
    guard let pop = findPopover() else { return false }
    guard let tl = findFirst(pop, { axStr($0, kAXRoleAttribute) == "AXButton" && axStr($0, kAXDescriptionAttribute) == "Thinking level" }) else {
        dismissPopovers()
        // 该模型/账号状态下不提供思考强度选项（实测条件显示）
        return false
    }
    _ = press(tl)
    usleep(1_500_000)
    guard let w2 = axWindow() else { return false }
    let pops = findAll(w2, depth: 0, { axStr($0, kAXRoleAttribute) == "AXPopover" })
    // 取最内层（按钮最少且含 Low/Medium/High 的那个）
    let candidates = pops.map { findAll($0, depth: 0, { axStr($0, kAXRoleAttribute) == "AXButton" }) }
    guard let inner = candidates.last(where: { !$0.isEmpty }) else { dismissPopovers(); return false }
    guard let target = inner.first(where: { axStr($0, kAXDescriptionAttribute).lowercased().hasPrefix(q) }) else {
        dismissPopovers(); return false
    }
    _ = press(target)
    usleep(1_200_000)
    dismissPopovers()
    return true
}

func currentThinking() -> String {
    let d = currentModel()   // 形如 "Neon Medium, Choose model"
    let first = d.split(separator: ",").first.map(String.init) ?? d
    let parts = first.split(separator: " ")
    return parts.count >= 2 ? String(parts.last!) : ""
}

// MARK: - 发送 / 读取

func isGenerating() -> Bool {
    byID(C.stopButton) != nil
}

@discardableResult
func inject(_ text: String) -> Bool {
    guard let c = composer() else { return false }
    guard AXUIElementSetAttributeValue(c, kAXValueAttribute as CFString, text as CFTypeRef) == .success else { return false }
    usleep(700_000)
    return axStr(c, kAXValueAttribute) == text
}

/// 等待 send_button 出现且 enabled，然后点击。返回是否真的发出。
@discardableResult
func submit(timeout: Double = 10) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let sb = byID(C.sendButton) {
            if axEnabled(sb) {
                _ = press(sb)
                usleep(1_200_000)
                // 验证：composer 应被清空，或 stop_button 出现
                let cleared = axStr(composer() ?? sb, kAXValueAttribute).isEmpty
                return cleared || isGenerating() || byID(C.sendButton) == nil
            }
        }
        usleep(250_000)
    }
    return false
}

/// 读取转录区可见文本。注意：AX 树是虚拟化的，只返回视口内节点。
/// 读取转录区可见文本。
/// 注意：主内容区是 WKWebView，节点多且个别节点会让 AX 调用阻塞，
/// 因此限制深度与访问节点数，超限即返回已收集的部分。
func readVisible(dedup: Bool = true, maxDepth: Int = 24, maxNodes: Int = 1200) -> [String] {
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

/// 轮询直到生成结束；结束后短暂等待让转录区渲染
func waitIdle(timeout: Double = 300) -> Bool {
    let start = Date()
    var idleTicks = 0
    while Date().timeIntervalSince(start) < timeout {
        if isGenerating() {
            idleTicks = 0
        } else {
            idleTicks += 1
            // 连续两次确认不在生成，再给渲染留时间
            if idleTicks >= 2 {
                usleep(1_500_000)
                if !isGenerating() { return true }
                idleTicks = 0
            }
        }
        usleep(900_000)
    }
    return false
}

// MARK: - 完成通知

/// 通过 gemini-net-bridge 的 agent 消息总线通知调用方（如果 bridge 在跑）。
/// 这样沙箱里的 agent 可以 bus_recv 收到结果，而不必轮询。
func notifyViaBus(agent: String, summary: String, convTitle: String) -> Bool {
    let bridge = "/tmp/gemini_bridge/bin/gemini-bridge"
    guard FileManager.default.isExecutableFile(atPath: bridge) else { return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: bridge)
    p.arguments = [
        "bus", "send",
        "--to", agent,
        "--from", "gemini-ax",
        "--prompt", "[gemini-ax] \(convTitle)\n\(summary)"
    ]
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

/// 发 macOS 本地通知（终端等场景下更直观）
func notifyMacOS(title: String, body: String) {
    let src = """
    display notification "\(body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" with title "\(title.replacingOccurrences(of: "\"", with: "\\\""))"
    """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", src]
    try? p.run(); p.waitUntilExit()
}

// MARK: - 会话 ↔ 模型映射

/// 持久化每个会话用过的模型：~/.config/gemini-ax/conv_models.json
/// 用途：list 时标注模型；ask 时判断是否需要切换。
func convModelPath() -> String {
    NSHomeDirectory() + "/.config/gemini-ax/conv_models.json"
}

func loadConvModels() -> [String: String] {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: convModelPath())),
          let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
    return m
}

func saveConvModel(convID: String, model: String) {
    guard !convID.isEmpty, !model.isEmpty else { return }
    var m = loadConvModels()
    // 只存短名（Neon / Carbon ...），去掉 ", Choose model" 尾巴
    let short = model.split(separator: ",").first.map(String.init)?
        .trimmingCharacters(in: .whitespaces) ?? model
    if m[convID] == short { return }
    m[convID] = short
    let dir = NSHomeDirectory() + "/.config/gemini-ax"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if let d = try? JSONEncoder().encode(m) {
        try? d.write(to: URL(fileURLWithPath: convModelPath()), options: .atomic)
    }
}

/// 当前会话的 identifier（用于映射键）
func currentConvID() -> String {
    guard let sb = axSidebar() else { return "" }
    // 侧栏里标记为当前的那一项：AXSelected 或 title 匹配
    if let sel = findFirst(sb, depth: 0, { el in
        axStr(el, kAXIdentifierAttribute).hasPrefix(C.convPrefix)
            && (axAttr(el, "AXSelected") as? NSNumber)?.boolValue == true
    }) {
        return axStr(sel, kAXIdentifierAttribute)
    }
    // 回退：用窗口标题反查
    let title = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
    let name = title.replacingOccurrences(of: "Gemini – ", with: "")
    return listConversations().first { $0.title == name }?.id ?? ""
}

// MARK: - 定时任务

/// 任务存储：~/.config/gemini-ax/schedule.json
struct ScheduledTask: Codable {
    var id: String
    var conv: String?          // 目标会话；nil 表示当前会话
    var text: String
    var everySec: Double       // 周期；<=0 表示一次性
    var mode: String?          // 发送前切换模式
    var timeout: Double
    var enabled: Bool
    var lastRun: Double        // unix ts，0 表示从未跑过
    var nextRun: Double        // 下次应触发时间
    var lastResult: String?    // 最近一次结果摘要（前 200 字）
}

func scheduleDir() -> String {
    let home = NSHomeDirectory()
    return home + "/.config/gemini-ax"
}

func schedulePath() -> String { scheduleDir() + "/schedule.json" }

func loadSchedule() -> [ScheduledTask] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: schedulePath())),
          let tasks = try? JSONDecoder().decode([ScheduledTask].self, from: data) else { return [] }
    return tasks
}

func saveSchedule(_ tasks: [ScheduledTask]) {
    try? FileManager.default.createDirectory(atPath: scheduleDir(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(tasks) {
        try? data.write(to: URL(fileURLWithPath: schedulePath()), options: .atomic)
    }
}

func nowTs() -> Double { Date().timeIntervalSince1970 }

/// tick：执行所有到期任务。由 launchd 定时调用，也可手动跑。
func runTick(dryRun: Bool) -> Int {
    var tasks = loadSchedule()
    let now = nowTs()
    var due = 0
    for i in tasks.indices {
        guard tasks[i].enabled else { continue }
        guard now >= tasks[i].nextRun else { continue }
        due += 1
        let t = tasks[i]
        if dryRun {
            print("DUE id=\(t.id) conv=\(t.conv ?? "<current>") text=\(t.text.prefix(40))")
            continue
        }
        // 执行：等价于 ask
        var ok = false
        var summary = ""
        if isGenerating() {
            summary = "skipped: Gemini still generating"
        } else {
            if let c = t.conv {
                if !switchConversation(c) {
                    summary = "conv not found: \(c)"
                } else if inject(t.text) && submit() {
                    let done = waitIdle(timeout: t.timeout)
                    let msgs = readVisible()
                    ok = done
                    summary = (done ? "ok" : "timeout") + ": " + msgs.suffix(2).joined(separator: " ")
                    if summary.count > 200 { summary = String(summary.prefix(200)) }
                } else {
                    summary = "inject/submit failed"
                }
            } else if inject(t.text) && submit() {
                let done = waitIdle(timeout: t.timeout)
                ok = done
                summary = done ? "ok" : "timeout"
            } else {
                summary = "inject/submit failed"
            }
        }
        tasks[i].lastRun = nowTs()
        tasks[i].lastResult = summary
        if tasks[i].everySec > 0 {
            tasks[i].nextRun = nowTs() + tasks[i].everySec
        } else {
            tasks[i].enabled = false        // 一次性任务执行后停用
            tasks[i].nextRun = 0
        }
        tasks[i].lastResult = (ok ? "ok " : "") + summary
        print("RAN id=\(t.id) result=\(summary.prefix(120))")
    }
    if !dryRun && due > 0 { saveSchedule(tasks) }
    if due == 0 && !dryRun { print("no due tasks") }
    return 0
}

/// 确保 launchd 已安装每 N 秒检查一次的 agent
func ensureLaunchAgent(intervalSec: Int) -> String {
    let home = NSHomeDirectory()
    let bin = home + "/.local/bin/gemini-ax"
    let plist = home + "/Library/LaunchAgents/com.local.gemini-ax-timer.plist"
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>com.local.gemini-ax-timer</string>
      <key>ProgramArguments</key>
      <array><string>\(bin)</string><string>tick</string></array>
      <key>StartInterval</key><integer>\(intervalSec)</integer>
      <key>RunAtLoad</key><false/>
      <key>StandardOutPath</key><string>\(home)/.config/gemini-ax/tick.log</string>
      <key>StandardErrorPath</key><string>\(home)/.config/gemini-ax/tick.log</string>
    </dict>
    </plist>
    """
    try? FileManager.default.createDirectory(atPath: home + "/.config/gemini-ax", withIntermediateDirectories: true)
    try? xml.write(toFile: plist, atomically: true, encoding: .utf8)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["bootstrap", "gui/\(getuid())", plist]
    try? p.run(); p.waitUntilExit()
    return plist
}

/// 读取当前会话的轮次数（来自 chat.turnNavigationScrubber 的 description，如 "Chat turn navigation, 3 turns"）
func currentTurnCount() -> Int {
    guard let w = axWindow(),
          let sc = findBounded(w, 0, 30, 3000, { axStr($0, kAXIdentifierAttribute) == "chat.turnNavigationScrubber" })
    else { return -1 }
    let d = axStr(sc, kAXDescriptionAttribute)
    let nums = d.split(separator: " ").compactMap { Int($0) }
    return nums.first ?? -1
}

/// 从当前可见消息中扣掉注入前已有的文本，只留下本次新增部分。
/// 视口可能滚动导致顺序变化，因此按「内容计数」对比而非位置。
func diffNewMessages(baseline: [String], current: [String], prompt: String) -> [String] {
    var counts: [String: Int] = [:]
    for b in baseline { counts[b, default: 0] += 1 }
    let promptTrim = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    var out: [String] = []
    for m in current {
        if counts[m, default: 0] > 0 {
            counts[m]! -= 1
            continue
        }
        // 用户输入的回显也排除掉
        let mt = m.trimmingCharacters(in: .whitespacesAndNewlines)
        if mt == promptTrim || mt.hasPrefix(promptTrim.prefix(40)) { continue }
        if mt.hasPrefix("Gemini is AI") { continue }
        out.append(m)
    }
    return out
}

// MARK: - 时间解析

func parseDuration(_ s: String) -> Double? {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    guard let last = t.last else { return nil }
    let numPart = String(t.dropLast())
    guard let v = Double(numPart) else { return nil }
    switch last {
    case "s": return v
    case "m": return v * 60
    case "h": return v * 3600
    case "d": return v * 86400
    default:
        return Double(t)   // 纯数字按秒
    }
}

/// 支持 HH:MM（今天该时刻，已过则明天）或 RFC3339
func parseAt(_ s: String?) -> Double? {
    guard let raw = s?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
    if let ts = ISO8601DateFormatter().date(from: raw) { return ts.timeIntervalSince1970 }
    let parts = raw.split(separator: ":")
    if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) {
        let cal = Calendar.current
        var comp = cal.dateComponents([.year, .month, .day], from: Date())
        comp.hour = h; comp.minute = m; comp.second = 0
        guard let target = cal.date(from: comp) else { return nil }
        return target.timeIntervalSince1970 > nowTs() ? target.timeIntervalSince1970
                                                       : target.addingTimeInterval(86400).timeIntervalSince1970
    }
    return nil
}

// MARK: - 参数解析

struct Args {
    var sub = ""
    var conv: String?
    var text: String?
    var textFile: String?
    var model: String?
    var thinking: String?
    var mode: String?
    var limit: Int = 0
    var newChat = false
    var wait = false
    var timeout: Double = 300
    var submitFlag = true
    var json = false
    var yes = false
    var every: String?        // 定时器周期，如 30m / 2h / 1d / 60s
    var id: String?           // 定时任务 id
    var once: Bool = false    // 一次性定时（配合 --at 或 --in）
    var at: String?           // 绝对时间 HH:MM 或 ISO8601
    var dryRun = false
    var notify: String?       // 通过 bridge bus 通知的 agent 名
    var notifyMac = false     // 发送 macOS 通知
}

func parseArgs() -> Args {
    var a = Args()
    let raw = Array(CommandLine.arguments.dropFirst())
    var i = 0
    var positional: [String] = []
    while i < raw.count {
        let x = raw[i]
        func val() -> String {
            i += 1
            return i < raw.count ? raw[i] : ""
        }
        switch x {
        case "--conv": a.conv = val()
        case "--text": a.text = val()
        case "--file": a.textFile = val()
        case "--model": a.model = val()
        case "--thinking": a.thinking = val()
        case "--mode": a.mode = val()
        case "--limit": a.limit = Int(val()) ?? 0
        case "--timeout": a.timeout = Double(val()) ?? 300
        case "--new": a.newChat = true
        case "--wait": a.wait = true
        case "--no-submit": a.submitFlag = false
        case "-y", "--yes": a.yes = true
        case "--every": a.every = val()
        case "--id": a.id = val()
        case "--once": a.once = true
        case "--at": a.at = val()
        case "--dry-run": a.dryRun = true
        case "--notify": a.notify = val()
        case "--notify-mac": a.notifyMac = true
        case "--json": a.json = true
        case "-h", "--help": usage()
        default:
            if x.hasPrefix("-") { fail(action: "args", error: "unknown flag \(x)") }
            positional.append(x)
        }
        i += 1
    }
    if let first = positional.first, a.sub.isEmpty {
        a.sub = first
        positional.removeFirst()
    }
    if a.text == nil, let p = positional.first { a.text = p }
    return a
}

func usage() -> Never {
    print("""
    gemini-ax — 无焦点驱动 Gemini 桌面客户端

    USAGE
      gemini-ax list                          列出所有会话
      gemini-ax state                         当前状态（模式/模型/思考强度/是否生成中）
      gemini-ax switch --conv <标题|id>       切换会话
      gemini-ax read [--conv X] [--limit N]   读取转录区可见文本
      gemini-ax delete --conv <标题|id> [-y]  删除会话（-y 跳过二次确认；已知不生效，见 README）

    TIMERS
      gemini-ax schedule --text "..." --every 30m [--conv X] [--mode task]
      gemini-ax schedule --text "..." --once --at 09:30
      gemini-ax schedule                    列出所有定时任务
      gemini-ax unschedule --id <id>        删除定时任务
      gemini-ax tick [--dry-run]            执行到期任务（launchd 每分钟调用）
      gemini-ax send --text <内容> [选项]     注入并发送
      gemini-ax ask  --text <内容> [选项]     发送 + 等待完成 + 返回回复
      gemini-ax new-chat [--mode task|chat]   新建会话
      gemini-ax mode task|chat                切换 Chat/Task 模式
      gemini-ax model <关键词>                选择模型 (auto/hydrogen/neon/carbon)
      gemini-ax thinking <low|medium|high>    设置思考强度

    SEND/ASK 选项
      --conv <标题|id>     目标会话（省略则用当前会话）
      --text <内容>        要发送的文本
      --file <路径>        从文件读取内容（与 --text 二选一）
      --mode task|chat     先切到指定模式
      --model <关键词>     先选模型
      --thinking <级别>    先设思考强度
      --new                先新建会话
      --no-submit          只注入不发送
      --wait               发送后等待生成完成（ask 默认开启）
      --timeout <秒>       等待上限，默认 300
      --json               输出 JSON（默认即 JSON）
      --notify <agent>     完成后通过 bridge bus 通知该 agent
      --notify-mac         完成后发 macOS 本地通知

    MENTION
      在 --text 中直接写 @连接器名 即可触发 MCP 连接器，例如：
        gemini-ax ask --text "@Gemini Net Bridge 执行 ls ~/Projects"

    NOTES
      全程不抢焦点。转录区是虚拟化的，read 只返回视口内节点。
    """)
    exit(0)
}

func fail(action: String, error: String) -> Never {
    var o = Out(); o.action = action; o.error = error
    o.emit()
}

// MARK: - main

let args = parseArgs()
if args.sub.isEmpty { usage() }

guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == C.bundleID }) else {
    fail(action: args.sub.isEmpty ? "init" : args.sub, error: "Gemini is not running")
}
axPID = app.processIdentifier
axApp = AXUIElementCreateApplication(axPID)
AXUIElementSetMessagingTimeout(axApp, C.axTimeout)
let sysWide = AXUIElementCreateSystemWide()
AXUIElementSetMessagingTimeout(sysWide, C.axTimeout)

guard AXIsProcessTrusted() else {
    fail(action: args.sub, error: "Accessibility permission not granted for the calling process")
}

var out = Out()
out.action = args.sub

switch args.sub {
case "list":
    let convs = listConversations()
    let known = loadConvModels()
    out.conversations = convs.map { c in
        var row = ["id": c.id, "title": c.title]
        if let m = known[c.id] { row["model"] = m }
        return row
    }
    out.ok = true

case "state":
    out.convID = currentConvID()
    out.mode = currentMode()
    out.model = currentModel()
    out.thinking = currentThinking()
    out.generating = isGenerating()
    out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
    out.ok = true

case "switch":
    guard let q = args.conv else { fail(action: "switch", error: "missing --conv") }
    guard switchConversation(q) else { fail(action: "switch", error: "conversation not found: \(q)") }
    out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
    out.ok = true

case "delete":
    guard let q = args.conv ?? args.text else {
        fail(action: "delete", error: "missing --conv <标题|id>")
    }
    let r = deleteConversation(q, skipConfirm: args.yes)
    if !r.ok { fail(action: "delete", error: r.error ?? "delete failed") }
    out.conversation = q
    out.ok = true

case "read":
    if let q = args.conv { guard switchConversation(q) else { fail(action: "read", error: "conversation not found: \(q)") } }
    var msgs = readVisible()
    if args.limit > 0, msgs.count > args.limit { msgs = Array(msgs.suffix(args.limit)) }
    out.messages = msgs
    out.text = msgs.joined(separator: "\n")
    out.ok = true

case "new-chat":
    guard let nc = newChatButton() else {
        fail(action: "new-chat", error: "new chat button not found")
    }
    _ = press(nc)
    usleep(2_500_000)
    if let m = args.mode, !setMode(m) {
        fail(action: "new-chat", error: "created chat but failed to switch mode to \(m)")
    }
    out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
    out.mode = currentMode()
    out.ok = true

case "mode":
    let want = args.text ?? args.mode ?? ""
    guard ["task", "chat"].contains(want.lowercased()) else { fail(action: "mode", error: "usage: gemini-ax mode task|chat") }
    guard setMode(want) else { fail(action: "mode", error: "failed to switch to \(want) (mode toggle absent or generation in progress)") }
    out.mode = currentMode()
    out.ok = true

case "model":
    guard let want = args.text, !want.isEmpty else { fail(action: "model", error: "usage: gemini-ax model <auto|hydrogen|neon|carbon>") }
    guard setModel(want) else {
        let avail = openModelPopover(); dismissPopovers()
        fail(action: "model", error: "model '\(want)' not found; available: \(avail.joined(separator: " | "))")
    }
    out.model = currentModel()
    out.ok = true

case "thinking":
    guard let want = args.text, !want.isEmpty else { fail(action: "thinking", error: "usage: gemini-ax thinking <low|medium|high>") }
    guard setThinking(want) else {
        let model = currentModel()
        fail(action: "thinking", error: "thinking level unavailable for current model (\(model)). The picker only appears for models that expose it; level options are Low/Medium/High.")
    }
    out.thinking = currentThinking()
    out.ok = true

case "tick":
    exit(Int32(runTick(dryRun: args.dryRun)))

case "schedule":
    // 列出 / 新增 / 删除
    if args.text == nil && args.conv == nil {
        let tasks = loadSchedule()
        if tasks.isEmpty { print("[]"); exit(0) }
        for t in tasks {
            let next = t.nextRun > 0 ? ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t.nextRun)) : "-"
            print("[\(t.id)] enabled=\(t.enabled) every=\(Int(t.everySec))s next=\(next)")
            print("    conv=\(t.conv ?? "<current>") text=\(t.text.prefix(60))")
            if let r = t.lastResult { print("    last=\(r.prefix(80))") }
        }
        exit(0)
    }
    // 新增
    guard let raw = args.text, !raw.isEmpty else { fail(action: "schedule", error: "missing --text") }
    let everySec: Double
    if args.once { everySec = 0 } else if let e = args.every { everySec = parseDuration(e) ?? 0 } else {
        fail(action: "schedule", error: "need --every <30m|2h|1d> or --once")
    }
    if everySec <= 0 && !args.once { fail(action: "schedule", error: "invalid --every value") }
    var tasks = loadSchedule()
    let id = args.id ?? "t\(Int(nowTs()))"
    let next = args.once ? (parseAt(args.at) ?? nowTs()) : (nowTs() + everySec)
    tasks.append(ScheduledTask(id: id, conv: args.conv, text: raw, everySec: everySec,
                               mode: args.mode, timeout: args.timeout, enabled: true,
                               lastRun: 0, nextRun: next, lastResult: nil))
    saveSchedule(tasks)
    _ = ensureLaunchAgent(intervalSec: 60)
    print("{\"ok\":true,\"id\":\"\(id)\",\"every_sec\":\(Int(everySec)),\"next_run\":\(next)}")
    exit(0)

case "unschedule":
    guard let id = args.id ?? args.text else { fail(action: "unschedule", error: "missing --id") }
    var tasks = loadSchedule()
    let before = tasks.count
    tasks.removeAll { $0.id == id }
    if tasks.count == before { fail(action: "unschedule", error: "task not found: \(id)") }
    saveSchedule(tasks)
    print("{\"ok\":true,\"removed\":\(id),\"remaining\":\(tasks.count)}")
    exit(0)

case "send", "ask":
    let isAsk = args.sub == "ask"
    // 内容来源
    var text = args.text ?? ""
    if let f = args.textFile {
        guard let s = try? String(contentsOfFile: f, encoding: .utf8) else {
            fail(action: args.sub, error: "cannot read file: \(f)")
        }
        text = s
    }
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        fail(action: args.sub, error: "missing --text or --file")
    }

    // 前置动作
    if args.newChat {
        guard let nc = newChatButton() else {
            fail(action: args.sub, error: "new chat button not found")
        }
        _ = press(nc); usleep(2_500_000)
    }
    if let q = args.conv {
        guard switchConversation(q) else { fail(action: args.sub, error: "conversation not found: \(q)") }
    }
    if isAsk && !args.wait { /* ask 默认等待 */ }
    // 生成中不能切模式/改模型
    if isGenerating() {
        fail(action: args.sub, error: "still generating; wait or stop first")
    }
    if let m = args.mode { guard setMode(m) else { fail(action: args.sub, error: "failed to switch mode to \(m)") } }
    if let m = args.model {
        // 只在模型确实不同的时候才切（避免无谓的 popover 操作）
        let cur = currentModel().lowercased()
        if !cur.contains(m.lowercased()) {
            guard setModel(m) else { fail(action: args.sub, error: "failed to set model \(m)") }
        } else {
            saveConvModel(convID: currentConvID(), model: currentModel())
        }
    } else {
        // 没指定模型：记录当前会话实际使用的模型
        saveConvModel(convID: currentConvID(), model: currentModel())
    }
    if let t = args.thinking { guard setThinking(t) else { fail(action: args.sub, error: "failed to set thinking \(t)") } }

    // 记录基线：视口文本 + 轮次数（用于提取本次新增的回复）
    let baseline = readVisible()
    let turnsBefore = currentTurnCount()

    // 注入
    guard inject(text) else { fail(action: args.sub, error: "failed to write composer (element not settable or app busy)") }
    if !args.submitFlag {
        out.ok = true
        out.text = axStr(composer() ?? axApp, kAXValueAttribute)
        out.emit()
    }
    guard submit() else { fail(action: args.sub, error: "submit failed (send_button never became enabled)") }

    if isAsk || args.wait {
        let start = Date()
        let done = waitIdle(timeout: args.timeout)
        out.elapsedSec = Date().timeIntervalSince(start)
        out.generating = isGenerating()
        // 重取窗口，避免长时间等待后旧引用失效
        var msgs = readVisible()
        if msgs.isEmpty {
            usleep(1_500_000)
            msgs = readVisible()
        }
        // 增量提取：扣掉注入前已存在的文本（可能因滚动而顺序变化，按内容匹配）
        var fresh = diffNewMessages(baseline: baseline, current: msgs, prompt: text)
        // 兜底：内容完全重复导致 diff 为空，但轮次确实增加了 —— 取最后一条非 prompt 文本
        if fresh.isEmpty {
            let turnsAfter = currentTurnCount()
            if turnsBefore >= 0 && turnsAfter > turnsBefore {
                let promptTrim = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidates = msgs.filter {
                    let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !t.isEmpty && t != promptTrim && !t.hasPrefix("Gemini is AI")
                }
                if let last = candidates.last { fresh = [last] }
            }
        }
        out.messages = fresh
        out.text = fresh.joined(separator: "\n")
        if !done {
            fail(action: args.sub, error: "timeout waiting for completion; partial output captured")
        }
        if fresh.isEmpty { out.error = "no new visible transcript text (virtualized viewport may have scrolled)" }
    }
    out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""

    // 完成通知
    if let agent = args.notify {
        let title = (out.conversation ?? "").replacingOccurrences(of: "Gemini – ", with: "")
        let body = (out.text ?? "").prefix(500).description
        _ = notifyViaBus(agent: agent, summary: body.isEmpty ? "(no text)" : body, convTitle: title)
    }
    if args.notifyMac {
        let title = "Gemini 已完成"
        let body = String((out.text ?? "").prefix(200))
        notifyMacOS(title: title, body: body.isEmpty ? (out.conversation ?? "") : body)
    }

    out.ok = true

default:
    fail(action: args.sub, error: "unknown subcommand: \(args.sub)")
}

out.emit()
