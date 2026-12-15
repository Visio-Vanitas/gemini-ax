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
    static let version = "0.2.0"
    static let bundleID = "com.google.GeminiMacOS"
    static let defaultAppPath = "/Applications/Gemini.app"
    static let axTimeout: Float = 8.0
    static let sessionLockTimeout: Double = 15.0
    static let axLockTimeout: Double = 10.0
    // 界面元素
    static let sendButton = "send_button"
    static let stopButton = "stop_button"
    static let modelSelector = "tab_stop_model_selector"
    static let modeAsk = "chat-input-mode-ask"
    static let modeAssign = "chat-input-mode-assign"
    static let convPrefix = "sidebar.conversation.c_"
}

// MARK: - 双层文件锁 (flock)

/// 基于 Darwin 原生 flock(2) 的非阻塞轮询 + 超时文件锁。
/// 打开时强制加 O_CLOEXEC，避免任何子进程意外继承锁句柄导致死锁。
final class FileLock {
    let name: String
    let path: String
    private var fd: Int32 = -1

    init(name: String, path: String) {
        self.name = name
        self.path = path
    }

    deinit {
        unlock()
    }

    func lock(timeout: Double, pollIntervalUs: useconds_t = 50_000) -> Bool {
        if fd >= 0 { return true }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let opened = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard opened >= 0 else { return false }
        let deadline = CFAbsoluteTimeGetCurrent() + max(0, timeout)
        while true {
            if flock(opened, LOCK_EX | LOCK_NB) == 0 {
                fd = opened
                return true
            }
            let err = errno
            if err == EINTR { continue }
            if err != EWOULDBLOCK {
                close(opened)
                return false
            }
            if CFAbsoluteTimeGetCurrent() >= deadline {
                close(opened)
                return false
            }
            usleep(pollIntervalUs)
        }
    }

    func unlock() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}

var sessionLock = FileLock(name: "session.lock", path: NSHomeDirectory() + "/.config/gemini-ax/session.lock")
var axLock = FileLock(name: "ax.lock", path: NSHomeDirectory() + "/.config/gemini-ax/ax.lock")
var axLockDepth = 0

/// 按 Gemini.app 实例 PID 隔离双层锁，多开实例间零锁竞争。
func configureLocks(for pid: pid_t) {
    let base = NSHomeDirectory() + "/.config/gemini-ax"
    sessionLock = FileLock(name: "session-\(pid).lock", path: "\(base)/session-\(pid).lock")
    axLock = FileLock(name: "ax-\(pid).lock", path: "\(base)/ax-\(pid).lock")
}

/// 全局锁序：必须先拿 session.lock，再拿 ax.lock，禁止反向获取。
func acquireSessionLock(action: String, timeout: Double = C.sessionLockTimeout) {
    guard sessionLock.lock(timeout: timeout) else {
        fail(action: action, error: "another gemini-ax session operation is in progress (\(sessionLock.name) timeout after \(Int(timeout))s)", code: "busy")
    }
}

/// 短持 AX 临界区锁（同进程内支持可重入计数，退出最外层时立刻释放）。
@discardableResult
func withAXLock<T>(action: String = "ax", timeout: Double = C.axLockTimeout, _ body: () -> T) -> T {
    if axLockDepth > 0 {
        axLockDepth += 1
        defer { axLockDepth -= 1 }
        return body()
    }
    guard axLock.lock(timeout: timeout) else {
        fail(action: action, error: "another gemini-ax AX read/write is in progress (\(axLock.name) timeout after \(Int(timeout))s)", code: "busy")
    }
    axLockDepth = 1
    defer {
        axLockDepth -= 1
        if axLockDepth == 0 { axLock.unlock() }
    }
    return body()
}

// MARK: - 输出

struct Out {
    var ok: Bool = false
    var action: String = ""
    var code: String?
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
    var partial: Bool?
    var turns: [[String: Any]]?
    var markdown: String?
    var cursor: String?
    var cursorLost: Bool?
    var hasNew: Bool?
    var truncated: Bool?
    var totalChars: Int?
    var total: Int?
    var returned: Int?
    var pid: Int32?
    var instances: [[String: Any]]?

    private func encodeDictArray(_ arr: [[String: Any]]) -> String {
        let rows = arr.map { d -> String in
            var kv: [String] = []
            for k in d.keys.sorted() {
                let v = d[k]!
                if let str = v as? String { kv.append("\"\(jsonEscape(k))\":\"\(jsonEscape(str))\"") }
                else if let b = v as? Bool { kv.append("\"\(jsonEscape(k))\":\(b)") }
                else if let n = v as? Int { kv.append("\"\(jsonEscape(k))\":\(n)") }
                else if let n = v as? Int32 { kv.append("\"\(jsonEscape(k))\":\(n)") }
                else if let arr = v as? [String] {
                    kv.append("\"\(jsonEscape(k))\":[\(arr.map { "\"\(jsonEscape($0))\"" }.joined(separator: ","))]")
                }
            }
            return "{" + kv.joined(separator: ",") + "}"
        }
        return "[" + rows.joined(separator: ",") + "]"
    }

    func emit() -> Never {
        var parts: [String] = []
        parts.append("\"ok\":\(ok)")
        parts.append("\"action\":\"\(jsonEscape(action))\"")
        if let cd = code { parts.append("\"code\":\"\(jsonEscape(cd))\"") }
        if let e = error { parts.append("\"error\":\"\(jsonEscape(e))\"") }
        if let p = pid { parts.append("\"pid\":\(p)") }
        if let c = conversation { parts.append("\"conversation\":\"\(jsonEscape(c))\"") }
        if let t = text { parts.append("\"text\":\"\(jsonEscape(t))\"") }
        if let m = messages {
            parts.append("\"messages\":[\(m.map { "\"\(jsonEscape($0))\"" }.joined(separator: ","))]")
        }
        if let cs = conversations {
            let rows = cs.map { d in
                "{" + d.keys.sorted().map { k in "\"\(jsonEscape(k))\":\"\(jsonEscape(d[k]!))\"" }.joined(separator: ",") + "}"
            }
            parts.append("\"conversations\":[\(rows.joined(separator: ","))]")
        }
        if let tot = total { parts.append("\"total\":\(tot)") }
        if let ret = returned { parts.append("\"returned\":\(ret)") }
        if let m = model { parts.append("\"model\":\"\(jsonEscape(m))\"") }
        if let t = thinking { parts.append("\"thinking\":\"\(jsonEscape(t))\"") }
        if let m = mode { parts.append("\"mode\":\"\(jsonEscape(m))\"") }
        if let g = generating { parts.append("\"generating\":\(g)") }
        if let e = elapsedSec { parts.append(String(format: "\"elapsed_sec\":%.2f", e)) }
        if let c = convID { parts.append("\"conv_id\":\"\(jsonEscape(c))\"") }
        if let p = partial { parts.append("\"partial\":\(p)") }
        if let cur = cursor, !cur.isEmpty { parts.append("\"cursor\":\"\(jsonEscape(cur))\"") }
        if let cl = cursorLost { parts.append("\"cursor_lost\":\(cl)") }
        if let hn = hasNew { parts.append("\"has_new\":\(hn)") }
        if let tr = truncated { parts.append("\"truncated\":\(tr)") }
        if let tc = totalChars { parts.append("\"total_chars\":\(tc)") }
        if let t = markdown { parts.append("\"markdown\":\"\(jsonEscape(t))\"") }
        if let ts = turns { parts.append("\"turns\":\(encodeDictArray(ts))") }
        if let ins = instances { parts.append("\"instances\":\(encodeDictArray(ins))") }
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
    let pressed: Bool = withAXLock(action: "switch") {
        guard let target = matchConversation(query) else { return false }
        guard let w = axSidebar(),
              let btn = findFirst(w, depth: 0, { axStr($0, kAXIdentifierAttribute) == target.id }) else { return false }
        _ = press(btn)
        return true
    }
    guard pressed else { return false }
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
                        seenThinkingBtn = true
                        if v == "Collapsed" { hasCollapsedThinking = true }
                    }
                    return
                }
                if role == "AXGroup" && seenThinkingBtn {
                    // 思考步骤容器：跟在思考按钮之后的兄弟 Group，内部可多层嵌套。
                    // 判定：该子树里只有 AXStaticText（没有 AXButton/标题），
                    // 且当前还没收集到任何正文 —— 说明它是推理步骤区。
                    if bodyParts.isEmpty {
                        var found: [String] = []
                        func collect(_ e: AXUIElement, _ dd: Int) {
                            if dd > 8 { return }
                            if axStr(e, kAXRoleAttribute) == "AXStaticText" {
                                let v = axStr(e, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !v.isEmpty { found.append(v) }
                            }
                            for cc in axChildren(e) { collect(cc, dd + 1) }
                        }
                        collect(el, 0)
                        if !found.isEmpty { thinking.append(contentsOf: found); return }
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
    var instance: Int?         // 可选：绑定到指定 Gemini.app 实例索引（如 1 专供定时任务）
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

/// tick：执行所有到期任务（与 daemon 共用 fork 子进程路径，自身绝不碰 AX）。
func runTick(dryRun: Bool) -> Int {
    if dryRun {
        let tasks = loadSchedule()
        let now = nowTs()
        var due = 0
        for t in tasks where t.enabled && now >= t.nextRun {
            due += 1
            print("DUE id=\(t.id) conv=\(t.conv ?? "<current>") text=\(t.text.prefix(40))")
        }
        let enabledCount = tasks.filter { $0.enabled }.count
        if due == 0 { print("no due tasks (\(enabledCount) enabled, \(tasks.count) total)") }
        return 0
    }
    let ran = executeDueTasksByFork()
    if ran == 0 {
        let tasks = loadSchedule()
        let enabledCount = tasks.filter { $0.enabled }.count
        print("no due tasks (\(enabledCount) enabled, \(tasks.count) total)")
    }
    return 0
}

/// 确保后台调度守护进程在跑。
///
/// 设计（采纳方案 3）：daemon **绝不碰 AX**，也不在 fork 前持任何 flock。
/// 实测 AX RPC 在 Gemini.app 主线程串行处理，多进程并发遍历会撞超时挂起，
/// 因此 daemon 只负责看表，到点后 fork 一次性 `gemini-ax ask` 子进程执行，
/// 子进程自行获取 session.lock / ax.lock 并继承终端的 TCC 授权，跑完即退。
func ensureTickDaemon(intervalSec: Int = 60) -> Bool {
    let pidPath = NSHomeDirectory() + "/.config/gemini-ax/tick.pid"
    if let raw = try? String(contentsOfFile: pidPath, encoding: .utf8),
       let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
       kill(pid, 0) == 0 {
        return true
    }
    guard let selfPath = Bundle.main.executablePath ?? CommandLine.arguments.first else { return false }
    let logPath = NSHomeDirectory() + "/.config/gemini-ax/tick.log"
    try? FileManager.default.createDirectory(
        atPath: NSHomeDirectory() + "/.config/gemini-ax", withIntermediateDirectories: true)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["daemon", "--interval", "\(intervalSec)"]
    p.standardInput = FileHandle.nullDevice
    if let fh = FileHandle(forWritingAtPath: logPath) {
        fh.seekToEndOfFile(); p.standardOutput = fh; p.standardError = fh
    } else {
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let fh = FileHandle(forWritingAtPath: logPath) { p.standardOutput = fh; p.standardError = fh }
    }
    do { try p.run() } catch { return false }
    let pid = p.processIdentifier
    try? "\(pid)".write(toFile: pidPath, atomically: true, encoding: .utf8)
    usleep(300_000)
    return kill(pid, 0) == 0
}

/// 常驻调度循环：只看表 + fork 子进程，不访问 AX、不持有 session.lock/ax.lock。
/// 注意：不要设置 signal(SIGCHLD, SIG_IGN)，否则会破坏 Process.waitUntilExit() 的子进程回收与退出码读取。
func runDaemon(intervalSec: Int) -> Int {
    let pidPath = NSHomeDirectory() + "/.config/gemini-ax/tick.pid"
    try? "\(getpid())".write(toFile: pidPath, atomically: true, encoding: .utf8)
    let cleanup: @convention(c) (Int32) -> Void = { _ in
        try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/.config/gemini-ax/tick.pid")
        exit(0)
    }
    signal(SIGTERM, cleanup); signal(SIGINT, cleanup)

    while true {
        _ = executeDueTasksByFork()
        sleep(UInt32(max(10, intervalSec)))
    }
}

/// 读取任务表，对到期任务 fork 一次性子进程执行。
/// daemon 本身不触碰 AX、不持锁 —— 真正的锁获取与 AX 操作全部发生在子进程里。
@discardableResult
func executeDueTasksByFork() -> Int {
    let snapshot = loadSchedule()
    let now = nowTs()
    var ran = 0
    guard let selfPath = Bundle.main.executablePath ?? CommandLine.arguments.first else { return 0 }

    for t in snapshot {
        guard t.enabled, now >= t.nextRun else { continue }
        ran += 1
        var a: [String] = ["ask", "--text", t.text, "--timeout", String(Int(t.timeout)), "--detail", "minimal"]
        if let c = t.conv { a += ["--conv", c] }
        if let m = t.mode { a += ["--mode", m] }
        if let inst = t.instance { a += ["--instance", String(inst)] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = a
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        var resultStr = ""
        do {
            try p.run()
            // 读空管道再 waitUntilExit，避免子进程输出撑满管道阻塞
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                resultStr = "ok"
            } else if let s = String(data: outData, encoding: .utf8), s.contains("\"code\":\"busy\"") {
                resultStr = "busy"
            } else {
                resultStr = "exit=\(p.terminationStatus)"
            }
        } catch {
            resultStr = "spawn failed: \(error)"
        }

        // 重新加载 schedule.json 后仅回写当前任务，避免覆盖 ask 期间外部新增/删除的任务
        var latest = loadSchedule()
        if let idx = latest.firstIndex(where: { $0.id == t.id }) {
            latest[idx].lastRun = nowTs()
            latest[idx].lastResult = resultStr
            if latest[idx].everySec > 0 {
                latest[idx].nextRun = nowTs() + latest[idx].everySec
            } else {
                latest[idx].enabled = false
                latest[idx].nextRun = 0
            }
            saveSchedule(latest)
        }
        print("[\(ISO8601DateFormatter().string(from: Date()))] ran \(t.id) \(resultStr)")
        fflush(stdout)
    }
    return ran
}

/// 读取当前会话的轮次数（来自 chat.turnNavigationScrubber 的 description）
func currentTurnCount() -> Int {
    guard let w = axWindow(),
          let sc = findBounded(w, 0, 30, 3000, { axStr($0, kAXIdentifierAttribute) == "chat.turnNavigationScrubber" })
    else { return -1 }
    let d = axStr(sc, kAXDescriptionAttribute)
    return d.split(separator: " ").compactMap { Int($0) }.first ?? -1
}

/// 从当前可见消息中扣掉注入前已有的文本，只留下本次新增部分。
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
        let mt = m.trimmingCharacters(in: .whitespacesAndNewlines)
        if mt == promptTrim || mt.hasPrefix(String(promptTrim.prefix(40))) { continue }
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
    var interval: Int = 60
    var md = false
    var withThinking = false
    var expandThinking = false // 显式展开折叠思考按钮并读取后还原
    var detail: String?       // minimal | normal | full
    var since: String?        // 增量读取游标（上次 read/ask 返回的 cursor）
    var maxChars: Int = 0     // 字符预算上限（超限截断保留尾部）
    var query: String?        // list 标题/id 关键字过滤
    var instance: Int?        // 多开实例索引（0-based，按 PID 升序）
    var pid: Int32?           // 直接指定 Gemini.app PID
    var spawn = false         // instances --spawn 启动新实例

    /// 从原始参数里取 --key 的整数值
    func intArg(_ key: String) -> Int? {
        let raw = Array(CommandLine.arguments.dropFirst())
        if let i = raw.firstIndex(of: key), i + 1 < raw.count { return Int(raw[i+1]) }
        return nil
    }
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
        case "--interval": a.interval = Int(val()) ?? 60
        case "--md": a.md = true
        case "--with-thinking": a.withThinking = true
        case "--expand-thinking": a.expandThinking = true
        case "--detail": a.detail = val().lowercased()
        case "--since": a.since = val()
        case "--max-chars": a.maxChars = Int(val()) ?? 0
        case "--query": a.query = val()
        case "--instance": a.instance = Int(val())
        case "--pid": a.pid = Int32(val())
        case "--spawn": a.spawn = true
        case "--json": a.json = true
        case "-h", "--help": usage()
        case "--version", "-V": a.sub = "version"
        default:
            if x.hasPrefix("-") { fail(action: "args", error: "unknown flag \(x)") }
            positional.append(x)
        }
        i += 1
    }
    if a.pid == nil, let envPid = ProcessInfo.processInfo.environment["GEMINI_AX_PID"], let p = Int32(envPid) {
        a.pid = p
    }
    if a.instance == nil, let envInst = ProcessInfo.processInfo.environment["GEMINI_AX_INSTANCE"], let idx = Int(envInst) {
        a.instance = idx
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
      gemini-ax instances [--spawn]                 列出所有 Gemini 实例（或启动新实例）
      gemini-ax list [--query Q] [--limit N]        列出/过滤侧栏会话
      gemini-ax state                               当前状态（模式/模型/思考强度/是否生成中）
      gemini-ax switch --conv <标题|id>             切换会话
      gemini-ax read [--conv X] [--limit N] [--since C] [--detail minimal|normal|full] [--max-chars N]
      gemini-ax delete --conv <标题|id> [-y]        删除会话（-y 跳过二次确认；已知不生效，见 README）

    TIMERS
      gemini-ax schedule --text "..." --every 30m [--conv X] [--mode task] [--instance N]
      gemini-ax schedule --text "..." --once --at 09:30
      gemini-ax schedule                            列出所有定时任务
      gemini-ax unschedule --id <id>                删除定时任务
      gemini-ax tick [--dry-run]                    执行到期任务
      gemini-ax send --text <内容> [选项]           注入并发送
      gemini-ax ask  --text <内容> [选项]           发送 + 等待完成 + 返回回复
      gemini-ax new-chat [--mode task|chat]         新建会话
      gemini-ax mode task|chat                      切换 Chat/Task 模式
      gemini-ax model <关键词>                      选择模型 (auto/hydrogen/neon/carbon)
      gemini-ax thinking <low|medium|high>          设置思考强度

    全局/输出选项
      --instance <N>       指定多开实例索引（0-based，按 PID 升序；亦支持 GEMINI_AX_INSTANCE）
      --pid <PID>          直接指定 Gemini.app 进程 PID（亦支持 GEMINI_AX_PID）
      --detail <级别>      minimal（仅最后一条助手正文）| normal（无 thinking）| full（含 thinking）
      --since <cursor>     增量读取：只返回该游标之后新增的 turns
      --max-chars <N>      字符上限（超限保留尾部并标记 truncated:true）
      --query <关键词>     list 按标题或 id 子串过滤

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

func fail(action: String, error: String, code: String? = nil) -> Never {
    var o = Out(); o.action = action; o.code = code; o.error = error
    o.emit()
}

// MARK: - main

let args = parseArgs()
if args.sub.isEmpty { usage() }
if args.sub == "version" {
    print("gemini-ax \(C.version)")
    exit(0)
}

// 非单实例 AX 命令先分发：保证 daemon / schedule / unschedule / tick / instances 绝不误触主实例锁
switch args.sub {
case "instances":
    var o = Out()
    o.action = "instances"
    if args.spawn {
        let r = spawnGeminiInstance()
        if let err = r.error { fail(action: "instances", error: err) }
        o.pid = r.pid
    }
    let apps = runningGeminiApps()
    let trusted = AXIsProcessTrusted()
    var rows: [[String: Any]] = []
    for (idx, a) in apps.enumerated() {
        var title = ""
        if trusted {
            let el = AXUIElementCreateApplication(a.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 2.0)
            if let w = axAttr(el, kAXMainWindowAttribute) as! AXUIElement? {
                title = axStr(w, kAXTitleAttribute)
            }
        }
        rows.append([
            "index": idx,
            "pid": a.processIdentifier,
            "active": a.isActive,
            "title": title
        ])
    }
    o.instances = rows
    o.total = rows.count
    o.ok = true
    o.emit()

case "daemon":
    let iv = args.intArg("--interval") ?? 60
    exit(Int32(runDaemon(intervalSec: iv)))

case "tick":
    exit(Int32(runTick(dryRun: args.dryRun)))

case "schedule":
    if args.text == nil && args.conv == nil {
        let tasks = loadSchedule()
        if tasks.isEmpty { print("[]"); exit(0) }
        for t in tasks {
            let next = t.nextRun > 0 ? ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t.nextRun)) : "-"
            let instStr = t.instance.map { " instance=\($0)" } ?? ""
            print("[\(t.id)] enabled=\(t.enabled) every=\(Int(t.everySec))s next=\(next)\(instStr)")
            print("    conv=\(t.conv ?? "<current>") text=\(t.text.prefix(60))")
            if let r = t.lastResult { print("    last=\(r.prefix(80))") }
        }
        exit(0)
    }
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
                               lastRun: 0, nextRun: next, lastResult: nil, instance: args.instance))
    saveSchedule(tasks)
    _ = ensureTickDaemon(intervalSec: 60)
    print("{\"ok\":true,\"id\":\"\(jsonEscape(id))\",\"every_sec\":\(Int(everySec)),\"next_run\":\(next)}")
    exit(0)

case "unschedule":
    guard let id = args.id ?? args.text else { fail(action: "unschedule", error: "missing --id") }
    var tasks = loadSchedule()
    let before = tasks.count
    tasks.removeAll { $0.id == id }
    if tasks.count == before { fail(action: "unschedule", error: "task not found: \(id)") }
    saveSchedule(tasks)
    print("{\"ok\":true,\"removed\":\"\(jsonEscape(id))\",\"remaining\":\(tasks.count)}")
    exit(0)

default:
    break
}

let geminiApps = runningGeminiApps()
guard !geminiApps.isEmpty else {
    fail(action: args.sub.isEmpty ? "init" : args.sub, error: "Gemini is not running")
}
let app: NSRunningApplication
if let wantPID = args.pid {
    guard let hit = geminiApps.first(where: { $0.processIdentifier == wantPID }) else {
        let avail = geminiApps.map { String($0.processIdentifier) }.joined(separator: ", ")
        fail(action: args.sub, error: "Gemini instance with pid \(wantPID) not found (running: \(avail))")
    }
    app = hit
} else if let idx = args.instance {
    guard idx >= 0 && idx < geminiApps.count else {
        fail(action: args.sub, error: "Gemini instance index \(idx) out of range (running: \(geminiApps.count))")
    }
    app = geminiApps[idx]
} else {
    app = geminiApps[0]
}
axPID = app.processIdentifier
configureLocks(for: axPID)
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
    let convs = withAXLock(action: "list") { listConversations() }
    let known = loadConvModels()
    var filtered = convs
    if let q = args.query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
        let low = q.lowercased()
        filtered = filtered.filter { $0.title.lowercased().contains(low) || $0.id.lowercased().contains(low) }
    }
    let totalCount = filtered.count
    if args.limit > 0, filtered.count > args.limit {
        filtered = Array(filtered.prefix(args.limit))
    }
    out.conversations = filtered.map { c in
        var row = ["id": c.id, "title": c.title]
        if let m = known[c.id] { row["model"] = m }
        return row
    }
    out.total = totalCount
    out.returned = filtered.count
    out.ok = true

case "state":
    withAXLock(action: "state") {
        out.pid = axPID
        out.convID = currentConvID()
        out.mode = currentMode()
        out.model = currentModel()
        out.thinking = currentThinking()
        out.generating = isGenerating()
        out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
    }
    out.ok = true

case "switch":
    guard let q = args.conv else { fail(action: "switch", error: "missing --conv") }
    acquireSessionLock(action: "switch")
    guard switchConversation(q) else { fail(action: "switch", error: "conversation not found: \(q)") }
    out.conversation = withAXLock(action: "switch") { axWindow().map { axStr($0, kAXTitleAttribute) } ?? "" }
    out.ok = true

case "delete":
    guard let q = args.conv ?? args.text else {
        fail(action: "delete", error: "missing --conv <标题|id>")
    }
    acquireSessionLock(action: "delete")
    let r = withAXLock(action: "delete") { deleteConversation(q, skipConfirm: args.yes) }
    if !r.ok { fail(action: "delete", error: r.error ?? "delete failed") }
    out.conversation = q
    out.ok = true

case "read":
    if let detail = args.detail, !["minimal", "normal", "full"].contains(detail) {
        fail(action: "read", error: "invalid --detail '\(detail)' (expected minimal|normal|full)")
    }
    if args.conv != nil || args.expandThinking {
        acquireSessionLock(action: "read")
    }
    if let q = args.conv {
        guard switchConversation(q) else { fail(action: "read", error: "conversation not found: \(q)") }
    }
    let allTurns = args.expandThinking ? readTurnsWithExpand(limit: args.limit) : readTurns()
    if let lastTurn = allTurns.last { out.cursor = turnCursor(lastTurn) }
    let sliced = applySince(allTurns, since: args.since)
    var turns = sliced.turns
    if args.since != nil {
        out.hasNew = !turns.isEmpty
        if sliced.cursorLost { out.cursorLost = true }
    }
    if args.limit > 0, turns.count > args.limit { turns = Array(turns.suffix(args.limit)) }

    if args.md {
        let md = turnsToMarkdown(turns)
        let t = truncateTail(md, maxChars: args.maxChars)
        out.markdown = t.text
        if t.truncated { out.truncated = true; out.totalChars = t.totalChars }
    } else if args.detail == "minimal" {
        // 省 token 模式：仅返回最后一条 assistant 回复正文（不回显 user、不带 thinking/summary）
        let lastAssistant = turns.last(where: { $0.role == "assistant" })?.text ?? ""
        let t = truncateTail(lastAssistant, maxChars: args.maxChars)
        out.text = t.text
        if t.truncated { out.truncated = true; out.totalChars = t.totalChars }
    } else {
        let includeThinking = args.withThinking || args.expandThinking || args.detail == "full"
        let includeSummary = (args.detail == nil || args.detail == "full")
        var remaining = args.maxChars
        var anyTruncated = false
        var origTotal = 0
        var built: [[String: Any]] = []
        for turn in turns.reversed() {
            origTotal += turn.text.count
            var txt = turn.text
            if args.maxChars > 0 {
                if remaining <= 0 {
                    anyTruncated = true
                    continue
                }
                if txt.count > remaining {
                    let t = truncateTail(txt, maxChars: remaining)
                    txt = t.text
                    anyTruncated = true
                    remaining = 0
                } else {
                    remaining -= txt.count
                }
            }
            var d: [String: Any] = ["role": turn.role, "text": txt]
            if includeSummary && !turn.summary.isEmpty { d["summary"] = turn.summary }
            if includeThinking {
                if !turn.thinking.isEmpty {
                    d["thinking"] = capThinkingSteps(turn.thinking)
                } else if turn.thinkingCollapsed {
                    d["thinking_collapsed"] = true
                }
            }
            built.append(d)
        }
        out.turns = built.reversed()
        if anyTruncated { out.truncated = true; out.totalChars = origTotal }
    }
    out.partial = true   // 转录区虚拟化：只包含视口内节点
    out.ok = true

case "new-chat":
    acquireSessionLock(action: "new-chat")
    let clicked: Bool = withAXLock(action: "new-chat") {
        guard let nc = newChatButton() else { return false }
        _ = press(nc)
        return true
    }
    guard clicked else { fail(action: "new-chat", error: "new chat button not found") }
    usleep(2_500_000)
    if let m = args.mode {
        let ok = withAXLock(action: "new-chat") { setMode(m) }
        if !ok { fail(action: "new-chat", error: "created chat but failed to switch mode to \(m)") }
    }
    withAXLock(action: "new-chat") {
        out.conversation = axWindow().map { axStr($0, kAXTitleAttribute) } ?? ""
        out.mode = currentMode()
    }
    out.ok = true

case "mode":
    let want = args.text ?? args.mode ?? ""
    guard ["task", "chat"].contains(want.lowercased()) else { fail(action: "mode", error: "usage: gemini-ax mode task|chat") }
    acquireSessionLock(action: "mode")
    let ok = withAXLock(action: "mode") { setMode(want) }
    guard ok else { fail(action: "mode", error: "failed to switch to \(want) (mode toggle absent or generation in progress)") }
    out.mode = withAXLock(action: "mode") { currentMode() }
    out.ok = true

case "model":
    guard let want = args.text, !want.isEmpty else { fail(action: "model", error: "usage: gemini-ax model <auto|hydrogen|neon|carbon>") }
    acquireSessionLock(action: "model")
    let ok = withAXLock(action: "model") { setModel(want) }
    guard ok else {
        let avail = withAXLock(action: "model") {
            let a = openModelPopover(); dismissPopovers(); return a
        }
        fail(action: "model", error: "model '\(want)' not found; available: \(avail.joined(separator: " | "))")
    }
    out.model = withAXLock(action: "model") { currentModel() }
    out.ok = true

case "thinking":
    guard let want = args.text, !want.isEmpty else { fail(action: "thinking", error: "usage: gemini-ax thinking <low|medium|high>") }
    acquireSessionLock(action: "thinking")
    let ok = withAXLock(action: "thinking") { setThinking(want) }
    guard ok else {
        let model = withAXLock(action: "thinking") { currentModel() }
        fail(action: "thinking", error: "thinking level unavailable for current model (\(model)). The picker only appears for models that expose it; level options are Low/Medium/High.")
    }
    out.thinking = withAXLock(action: "thinking") { currentThinking() }
    out.ok = true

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

    // 写/切会话全程持有 session.lock；内部各 AX 步骤短持 ax.lock，waitIdle sleep 期间释放 ax.lock
    acquireSessionLock(action: args.sub)

    // 前置动作
    if args.newChat {
        let clicked: Bool = withAXLock(action: args.sub) {
            guard let nc = newChatButton() else { return false }
            _ = press(nc)
            return true
        }
        guard clicked else { fail(action: args.sub, error: "new chat button not found") }
        usleep(2_500_000)
    }
    if let q = args.conv {
        guard switchConversation(q) else { fail(action: args.sub, error: "conversation not found: \(q)") }
    }
    if isAsk && !args.wait { /* ask 默认等待 */ }
    // 生成中不能切模式/改模型
    if withAXLock(action: args.sub, { isGenerating() }) {
        fail(action: args.sub, error: "still generating; wait or stop first")
    }
    if let m = args.mode {
        let ok = withAXLock(action: args.sub) { setMode(m) }
        guard ok else { fail(action: args.sub, error: "failed to switch mode to \(m)") }
    }
    if let m = args.model {
        let switched: Bool = withAXLock(action: args.sub) {
            let cur = currentModel().lowercased()
            if !cur.contains(m.lowercased()) {
                return setModel(m)
            } else {
                saveConvModel(convID: currentConvID(), model: currentModel())
                return true
            }
        }
        guard switched else { fail(action: args.sub, error: "failed to set model \(m)") }
    } else {
        withAXLock(action: args.sub) {
            saveConvModel(convID: currentConvID(), model: currentModel())
        }
    }
    if let t = args.thinking {
        let ok = withAXLock(action: args.sub) { setThinking(t) }
        guard ok else { fail(action: args.sub, error: "failed to set thinking \(t)") }
    }

    if let detail = args.detail, !["minimal", "normal", "full"].contains(detail) {
        fail(action: args.sub, error: "invalid --detail '\(detail)' (expected minimal|normal|full)")
    }

    // 记录基线：结构化 turns 游标 + 扁平视口文本 + 轮次数（用于提取本次新增回复）
    let baselineTurns = readTurns()
    let baselineCursor = baselineTurns.last.map(turnCursor)
    let baseline = readVisible()
    let turnsBefore = withAXLock(action: args.sub) { currentTurnCount() }

    // 注入
    guard inject(text) else { fail(action: args.sub, error: "failed to write composer (element not settable or app busy)") }
    if !args.submitFlag {
        out.ok = true
        out.text = withAXLock(action: args.sub) { axStr(composer() ?? axApp, kAXValueAttribute) }
        out.emit()
    }
    guard submit() else { fail(action: args.sub, error: "submit failed (send_button never became enabled)") }
    if !isAsk && !args.wait, let bc = baselineCursor {
        out.cursor = bc
    }

    if isAsk || args.wait {
        let start = Date()
        let done = waitIdle(timeout: args.timeout, action: args.sub)
        out.elapsedSec = Date().timeIntervalSince(start)
        out.generating = withAXLock(action: args.sub) { isGenerating() }

        // 优先走结构化 readTurns()，天然剥离用户输入与思考步骤
        var afterTurns = readTurns()
        if afterTurns.isEmpty {
            usleep(1_500_000)
            afterTurns = readTurns()
        }
        if let lastTurn = afterTurns.last { out.cursor = turnCursor(lastTurn) }
        let newTurns = applySince(afterTurns, since: baselineCursor).turns
        let newAssistantTurns = newTurns.filter { $0.role == "assistant" }

        var replyText = ""
        var fresh: [String] = []
        if !newAssistantTurns.isEmpty {
            fresh = newAssistantTurns.map { $0.text }.filter { !$0.isEmpty }
            replyText = fresh.joined(separator: "\n\n")
            if args.detail == "full" || args.withThinking {
                out.turns = newAssistantTurns.map { t in
                    var d: [String: Any] = ["role": t.role, "text": t.text]
                    if !t.summary.isEmpty { d["summary"] = t.summary }
                    if !t.thinking.isEmpty { d["thinking"] = capThinkingSteps(t.thinking) }
                    return d
                }
            }
        } else {
            // 回退到扁平 diff（兼容无 AXRow 结构或视口滚动后）
            var msgs = readVisible()
            if msgs.isEmpty {
                usleep(1_500_000)
                msgs = readVisible()
            }
            fresh = diffNewMessages(baseline: baseline, current: msgs, prompt: text)
            if fresh.isEmpty {
                let turnsAfter = withAXLock(action: args.sub) { currentTurnCount() }
                if turnsBefore >= 0 && turnsAfter > turnsBefore {
                    let promptTrim = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let candidates = msgs.filter {
                        let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        return !t.isEmpty && t != promptTrim && !t.hasPrefix("Gemini is AI")
                    }
                    if let last = candidates.last { fresh = [last] }
                }
            }
            replyText = fresh.joined(separator: "\n")
        }

        let capped = truncateTail(replyText, maxChars: args.maxChars)
        out.text = capped.text
        if capped.truncated { out.truncated = true; out.totalChars = capped.totalChars }
        // v0.1.0 兼容：未指定 --detail 时保留 messages；指定 --detail minimal/normal 时不再双倍重复输出 messages
        if args.detail == nil {
            out.messages = fresh
        }
        out.partial = true
        if !done {
            out.ok = false
            out.error = "timeout waiting for completion; partial output captured"
            out.emit()
        }
        if replyText.isEmpty { out.error = "no new visible transcript text (virtualized viewport may have scrolled)" }
    }
    out.conversation = withAXLock(action: args.sub) { axWindow().map { axStr($0, kAXTitleAttribute) } ?? "" }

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
