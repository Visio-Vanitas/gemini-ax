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
    static let version = "0.3.0"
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
    var candidates: [[String: Any]]?
    var recommendations: [[String: Any]]?
    var watchID: String?
    var notificationPath: String?

    private func encodeDictArray(_ arr: [[String: Any]]) -> String {
        let rows = arr.map { d -> String in
            var kv: [String] = []
            for k in d.keys.sorted() {
                let v = d[k]!
                if let str = v as? String { kv.append("\"\(jsonEscape(k))\":\"\(jsonEscape(str))\"") }
                else if let b = v as? Bool { kv.append("\"\(jsonEscape(k))\":\(b)") }
                else if let n = v as? Int { kv.append("\"\(jsonEscape(k))\":\(n)") }
                else if let n = v as? Int32 { kv.append("\"\(jsonEscape(k))\":\(n)") }
                else if let n = v as? Double { kv.append("\"\(jsonEscape(k))\":\(n)") }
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
        if let cs = candidates { parts.append("\"candidates\":\(encodeDictArray(cs))") }
        if let rs = recommendations { parts.append("\"recommendations\":\(encodeDictArray(rs))") }
        if let wid = watchID { parts.append("\"watch_id\":\"\(jsonEscape(wid))\"") }
        if let np = notificationPath { parts.append("\"notification_path\":\"\(jsonEscape(np))\"") }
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

// MARK: - 会话推荐与目标解析
//
// 目的：防止 agent 忘记复用会话（反复新建）或把提示词发到错误的会话里。
// - 推荐：用提示词与标题的轻量 token 重合度 + 侧栏最近使用偏好给候选会话打分
// - 解析：id / 精确标题 / 唯一子串；出现歧义时直接报错并列出候选，绝不抢先猜一个

/// 提取用于匹配的 token：英文/数字小写词（长度>=2）+ CJK 单字与二元组。
func recommendTokens(_ s: String) -> Set<String> {
    let stop: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "have", "will", "please",
        "you", "are", "can", "into", "about", "what", "how", "why", "use", "using",
        "请", "帮我", "一下", "这个", "那个", "我们", "你们", "然后", "以及", "帮我看看", "可以"
    ]
    func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) ||
               (v >= 0x3040 && v <= 0x30FF) || (v >= 0xAC00 && v <= 0xD7AF)
    }
    var toks = Set<String>()
    var word = ""
    var cjk: [Character] = []
    func flushWord() {
        if word.count >= 2 { toks.insert(word) }
        word = ""
    }
    func flushCJK() {
        if cjk.count >= 2 {
            for i in 0..<(cjk.count - 1) { toks.insert(String(cjk[i...i + 1])) }
        } else if cjk.count == 1 {
            toks.insert(String(cjk[0]))
        }
        cjk.removeAll()
    }
    for ch in s.lowercased() {
        if ch.isASCII && (ch.isLetter || ch.isNumber) {
            flushCJK(); word.append(ch)
        } else if isCJK(ch) {
            flushWord(); cjk.append(ch)
        } else {
            flushWord(); flushCJK()
        }
    }
    flushWord(); flushCJK()
    return toks.subtracting(stop)
}

/// 简单推荐：标题 token 命中（命中查询比例 0.6 + 标题覆盖 0.4）+ 最近使用微弱加权。
/// 侧栏列表本身按最近使用排序，所以下标越小越新。
func recommendConversations(_ query: String, limit: Int = 5) -> [[String: Any]] {
    let all = listConversations()
    let qToks = recommendTokens(query)
    let known = loadConvModels()
    let n = max(all.count, 1)
    var scored: [(idx: Int, id: String, title: String, score: Double, matched: [String])] = []
    for (idx, c) in all.enumerated() {
        let tToks = recommendTokens(c.title)
        let matched = Array(qToks.intersection(tToks)).sorted()
        let qCover = qToks.isEmpty ? 0.0 : Double(matched.count) / Double(qToks.count)
        let tCover = tToks.isEmpty ? 0.0 : Double(matched.count) / Double(tToks.count)
        let recency = 0.15 * (1.0 - Double(idx) / Double(n))
        let score = matched.isEmpty ? recency * 0.5 : (qCover * 0.6 + tCover * 0.4) + recency
        scored.append((idx, c.id, c.title, score, matched))
    }
    scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.idx < $1.idx }
    return scored.prefix(max(1, limit)).map { r in
        var d: [String: Any] = [
            "id": r.id,
            "title": r.title,
            "score": (r.score * 1000).rounded() / 1000,
            "matched": r.matched
        ]
        if let m = known[r.id] { d["model"] = m }
        if r.idx == 0 { d["most_recent"] = true }
        return d
    }
}

/// 目标解析结果：解析失败时给出明确 code 与候选，绝不靠子串猜测发送目标。
struct ConvTargetResolution {
    var id: String?
    var title: String?
    var error: String?
    var code: String?
    var candidates: [[String: Any]] = []
}

func resolveConversationTarget(_ query: String) -> ConvTargetResolution {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty {
        return ConvTargetResolution(error: "empty conversation query (pass an id or exact title)", code: "target_required")
    }
    let all = listConversations()
    if let exact = all.first(where: { $0.id == q || $0.id == C.convPrefix + q }) {
        return ConvTargetResolution(id: exact.id, title: exact.title)
    }
    let low = q.lowercased()
    if let t = all.first(where: { $0.title.lowercased() == low }) {
        return ConvTargetResolution(id: t.id, title: t.title)
    }
    let contained = all.filter { $0.title.lowercased().contains(low) }
    if contained.count == 1 {
        return ConvTargetResolution(id: contained[0].id, title: contained[0].title)
    }
    if contained.count > 1 {
        let prefix = contained.filter { $0.title.lowercased().hasPrefix(low) }
        if prefix.count == 1 {
            return ConvTargetResolution(id: prefix[0].id, title: prefix[0].title)
        }
        let cands = contained.prefix(8).map { ["id": $0.id, "title": $0.title] }
        return ConvTargetResolution(
            error: "ambiguous conversation query '\(query)': \(contained.count) conversations match; pass a full conversation id or exact title",
            code: "ambiguous_conversation",
            candidates: Array(cands)
        )
    }
    // 没命中时把最相近的推荐带回去，方便 agent 自行改选或显式 --new
    let recs = recommendConversations(query, limit: 5)
    return ConvTargetResolution(
        error: "conversation not found: \(query) (use --conv <id|title> from recommendations, or --new)",
        code: "conversation_not_found",
        candidates: recs
    )
}

func matchConversation(_ query: String) -> (id: String, title: String)? {
    let r = resolveConversationTarget(query)
    guard let id = r.id, let title = r.title else { return nil }
    return (id, title)
}

/// 解析失败时输出结构化错误（含 code 与 candidates），供 agent 自行改选。
func failTargetResolution(action: String, query: String, _ r: ConvTargetResolution) -> Never {
    var o = Out()
    o.action = action
    o.ok = false
    o.code = r.code
    o.error = r.error
    o.candidates = r.candidates
    o.emit()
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

// MARK: - 配置与可选网桥/文件桥增强 (gemini-net-bridge 融合)

struct BridgeConfig: Codable {
    var enabled: Bool = true
    var queueDir: String = "/tmp/gemini_bridge"
    var extraQueues: [String] = []
    var defaultTimeoutSec: Double = 120
    var staleOutboxTTLSec: Double = 3600

    enum CodingKeys: String, CodingKey {
        case enabled
        case queueDir = "queue_dir"
        case extraQueues = "extra_queues"
        case defaultTimeoutSec = "default_timeout_sec"
        case staleOutboxTTLSec = "stale_outbox_ttl_sec"
    }
}

struct AppConfig: Codable {
    var bridge: BridgeConfig = BridgeConfig()
}

func appConfigPath() -> String {
    NSHomeDirectory() + "/.config/gemini-ax/config.json"
}

func loadAppConfig() -> AppConfig {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: appConfigPath())),
          let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else {
        return AppConfig()
    }
    return cfg
}

func saveAppConfig(_ cfg: AppConfig) {
    let dir = NSHomeDirectory() + "/.config/gemini-ax"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(cfg) {
        try? data.write(to: URL(fileURLWithPath: appConfigPath()), options: .atomic)
    }
}

func parseBoolEnv(_ raw: String?) -> Bool? {
    guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty else { return nil }
    if ["0", "false", "off", "no", "disable", "disabled"].contains(s) { return false }
    if ["1", "true", "on", "yes", "enable", "enabled"].contains(s) { return true }
    return nil
}

func normalizeQueueAlias(_ raw: String) -> String {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    switch s.lowercased() {
    case "gemini", "default": return "/tmp/gemini_bridge"
    default: return (s as NSString).expandingTildeInPath
    }
}

func resolveBridgeConfig(args: Args) -> BridgeConfig {
    var cfg = loadAppConfig().bridge
    if let envEnabled = parseBoolEnv(ProcessInfo.processInfo.environment["GEMINI_AX_BRIDGE"]) {
        cfg.enabled = envEnabled
    }
    if let envQ = ProcessInfo.processInfo.environment["GEMINI_AX_BRIDGE_QUEUE"], !envQ.isEmpty {
        cfg.queueDir = normalizeQueueAlias(envQ)
    }
    if let flagEnabled = args.bridgeEnabledOverride {
        cfg.enabled = flagEnabled
    }
    if let flagQ = args.queue, !flagQ.isEmpty {
        cfg.queueDir = normalizeQueueAlias(flagQ)
    }
    return cfg
}

func bridgeHeartbeat(queueDir: String, fallbackDir: String = "/tmp/gemini_bridge") -> (alive: Bool, info: [String: Any]?) {
    let primary = (queueDir as NSString).appendingPathComponent("heartbeat.json")
    let fallback = (fallbackDir as NSString).appendingPathComponent("heartbeat.json")
    let path = FileManager.default.fileExists(atPath: primary) ? primary : fallback
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return (false, nil)
    }
    let now = Date().timeIntervalSince1970
    let updatedAt = (obj["updated_at"] as? Double) ?? (obj["updated_at"] as? NSNumber)?.doubleValue ?? 0
    let pid = (obj["pid"] as? Int32) ?? (obj["pid"] as? NSNumber)?.int32Value ?? 0
    let fresh = (now - updatedAt) < 35.0
    let pidAlive = pid > 1 ? (kill(pid, 0) == 0) : fresh
    return (fresh && pidAlive, obj)
}

func bridgeQueueCounts(queueDir: String) -> [String: Int] {
    let fm = FileManager.default
    var counts: [String: Int] = [:]
    for sub in ["inbox", "processing", "outbox", "processed"] {
        let p = (queueDir as NSString).appendingPathComponent(sub)
        let items = (try? fm.contentsOfDirectory(atPath: p)) ?? []
        counts[sub] = items.filter { $0.hasSuffix(".json") }.count
    }
    return counts
}

/// 原生文件队列提交：原子写 inbox/.<id>.tmp -> rename -> 轮询 outbox/<id>.result.json -> 超时自动清理未消费请求。
func bridgeSubmit(queueDir: String, action: String, params: [String: Any], timeoutSec: Double) -> [String: Any] {
    let hb = bridgeHeartbeat(queueDir: queueDir)
    guard hb.alive else {
        return [
            "ok": false,
            "action": action,
            "code": "bridge_unavailable",
            "queue_dir": queueDir,
            "error": "gemini-net-bridge daemon is not running or heartbeat is stale (queue: \(queueDir))"
        ]
    }

    let fm = FileManager.default
    let inboxDir = (queueDir as NSString).appendingPathComponent("inbox")
    let outboxDir = (queueDir as NSString).appendingPathComponent("outbox")
    try? fm.createDirectory(atPath: inboxDir, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: outboxDir, withIntermediateDirectories: true)

    let ms = Int64(Date().timeIntervalSince1970 * 1000)
    let randHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    let jobID = "\(action)_\(ms)_\(randHex)"

    let reqObj: [String: Any] = [
        "id": jobID,
        "action": action,
        "timeout_sec": Int(max(5.0, timeoutSec)),
        "created_at": Date().timeIntervalSince1970,
        "params": params
    ]
    guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj, options: [.sortedKeys]) else {
        return ["ok": false, "action": action, "code": "encode_error", "error": "failed to encode bridge request"]
    }

    let tmpPath = (inboxDir as NSString).appendingPathComponent(".\(jobID).json.tmp")
    let finalPath = (inboxDir as NSString).appendingPathComponent("\(jobID).json")
    let outPath = (outboxDir as NSString).appendingPathComponent("\(jobID).result.json")

    do {
        try reqData.write(to: URL(fileURLWithPath: tmpPath), options: [])
        if rename(tmpPath, finalPath) != 0 {
            try? fm.removeItem(atPath: tmpPath)
            return ["ok": false, "action": action, "code": "enqueue_failed", "error": "rename into inbox failed: errno=\(errno)"]
        }
    } catch {
        try? fm.removeItem(atPath: tmpPath)
        return ["ok": false, "action": action, "code": "enqueue_failed", "error": "failed to write inbox job: \(error.localizedDescription)"]
    }

    let deadline = CFAbsoluteTimeGetCurrent() + max(2.0, timeoutSec + 5.0)
    while CFAbsoluteTimeGetCurrent() < deadline {
        if fm.fileExists(atPath: outPath), let data = try? Data(contentsOf: URL(fileURLWithPath: outPath)),
           var resp = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let status = (resp["status"] as? String) ?? ""
            let exitCode = (resp["exit_code"] as? Int) ?? (status == "completed" ? 0 : 1)
            resp["ok"] = (status == "completed" && exitCode == 0)
            resp["queue_dir"] = queueDir
            return resp
        }
        usleep(40_000)
    }

    // 超时后清理仍滞留在 inbox 的孤儿请求，避免迟到执行
    if fm.fileExists(atPath: finalPath) {
        try? fm.removeItem(atPath: finalPath)
    }
    return [
        "ok": false,
        "action": action,
        "id": jobID,
        "code": "bridge_timeout",
        "queue_dir": queueDir,
        "error": "timed out waiting for bridge outbox response after \(Int(timeoutSec))s"
    ]
}

/// 清理 outbox / processed 中超过 TTL 的历史文件，防止队列目录膨胀。
func bridgeGC(queueDir: String, ttlSec: Double, dryRun: Bool) -> [String: Any] {
    let fm = FileManager.default
    let cutoff = Date().timeIntervalSince1970 - max(60.0, ttlSec)
    var scanned = 0
    var removed = 0
    for sub in ["outbox", "processed"] {
        let dir = (queueDir as NSString).appendingPathComponent(sub)
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
        for name in items where name.hasSuffix(".json") {
            scanned += 1
            let full = (dir as NSString).appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: full),
               let mtime = attrs[.modificationDate] as? Date,
               mtime.timeIntervalSince1970 < cutoff {
                if !dryRun {
                    try? fm.removeItem(atPath: full)
                }
                removed += 1
            }
        }
    }
    return [
        "ok": true,
        "action": "bridge",
        "sub": "gc",
        "queue_dir": queueDir,
        "ttl_sec": Int(max(60.0, ttlSec)),
        "dry_run": dryRun,
        "scanned": scanned,
        "removed": removed
    ]
}

// MARK: - 完成通知

/// 通过原生文件队列向 gemini-net-bridge agent 总线投递完成通知。
/// 遵循 bridge 可选开关：若关闭或网桥未运行则静默跳过返回 false，不影响主流程。
func notifyViaBus(agent: String, summary: String, convTitle: String) -> Bool {
    let cfg = resolveBridgeConfig(args: args)
    guard cfg.enabled else { return false }
    let resp = bridgeSubmit(
        queueDir: cfg.queueDir,
        action: "bus_send",
        params: [
            "from": "gemini-ax",
            "to": agent,
            "prompt": "[gemini-ax] \(convTitle)\n\(summary)"
        ],
        timeoutSec: 15.0
    )
    return (resp["ok"] as? Bool) == true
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

// MARK: - 异步完成监听与 Agent 唤醒（Watch & Local Inbox）

struct PendingWatch: Codable {
    let id: String
    let pid: Int32
    let convId: String
    let conversation: String
    let baselineCursor: String
    let promptPreview: String
    let notifyAgent: String?
    let notifyMac: Bool
    let createdAt: Double
    let maxWaitSec: Double
    var status: String          // "pending" | "delivering" | "delivered" | "expired"
    var seenGenerating: Bool
    var idleStreak: Int
    var switchedAway: Bool
    var deliveryAttempts: Int
    var nextRetryAt: Double
    var lastError: String?
    var replyText: String?
    var replyCursor: String?
    var notificationPath: String?
}

struct LocalNotificationRecord: Codable {
    let watchId: String
    let pid: Int32
    let convId: String
    let conversation: String
    let promptPreview: String
    let baselineCursor: String
    let replyCursor: String
    let text: String
    let notifyAgent: String?
    let createdAt: Double
    let completedAt: Double
    let elapsedSec: Double
    var deliveredVia: [String]
    var busDelivered: Bool
    var deduped: Bool
    var acked: Bool
}

func pendingWatchesPath() -> String {
    (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/pending_notifications.json")
}

func watchesLockPath() -> String {
    (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/watches.lock")
}

func notificationsDirPath() -> String {
    (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/notifications")
}

func watchDedupPath() -> String {
    (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/watch_dedup.json")
}

func withWatchesLock<T>(_ body: () -> T) -> T {
    let lp = watchesLockPath()
    let dir = (lp as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let fd = open(lp, O_CREAT | O_RDWR, 0o600)
    if fd < 0 { return body() }
    defer { flock(fd, LOCK_UN); close(fd) }
    let deadline = CFAbsoluteTimeGetCurrent() + 5.0
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        if CFAbsoluteTimeGetCurrent() > deadline { break }
        usleep(20_000)
    }
    return body()
}

func loadPendingWatchesUnlocked() -> [PendingWatch] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: pendingWatchesPath())), !data.isEmpty,
          let list = try? JSONDecoder().decode([PendingWatch].self, from: data) else {
        return []
    }
    return list
}

func savePendingWatchesUnlocked(_ list: [PendingWatch]) {
    let p = pendingWatchesPath()
    let dir = (p as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(list) else { return }
    let tmp = p + ".tmp.\(getpid())"
    try? data.write(to: URL(fileURLWithPath: tmp))
    rename(tmp, p)
}

func activePendingWatchCount() -> Int {
    let list = loadPendingWatchesUnlocked()
    return list.filter { $0.status == "pending" || $0.status == "delivering" }.count
}

func makeWatchID() -> String {
    let ms = Int64(Date().timeIntervalSince1970 * 1000)
    let r = UInt32.random(in: 0...UInt32.max)
    return String(format: "w_%lld_%06x", ms, r & 0xFFFFFF)
}

func registerWatch(
    pid: Int32,
    convId: String,
    conversation: String,
    baselineCursor: String,
    promptPreview: String,
    notifyAgent: String?,
    notifyMac: Bool,
    maxWaitSec: Double = 1800.0,
    seenGenerating: Bool = false
) -> PendingWatch {
    let now = Date().timeIntervalSince1970
    let w = PendingWatch(
        id: makeWatchID(),
        pid: pid,
        convId: convId,
        conversation: conversation,
        baselineCursor: baselineCursor,
        promptPreview: String(promptPreview.prefix(200)),
        notifyAgent: notifyAgent,
        notifyMac: notifyMac,
        createdAt: now,
        maxWaitSec: max(30.0, maxWaitSec),
        status: "pending",
        seenGenerating: seenGenerating,
        idleStreak: 0,
        switchedAway: false,
        deliveryAttempts: 0,
        nextRetryAt: 0,
        lastError: nil,
        replyText: nil,
        replyCursor: nil,
        notificationPath: nil
    )
    withWatchesLock {
        var list = loadPendingWatchesUnlocked()
        list.append(w)
        savePendingWatchesUnlocked(list)
    }
    return w
}

func isDedupDeliveredUnlocked(key: String) -> Bool {
    guard !key.isEmpty,
          let data = try? Data(contentsOf: URL(fileURLWithPath: watchDedupPath())),
          let arr = try? JSONDecoder().decode([String].self, from: data) else {
        return false
    }
    return arr.contains(key)
}

func markDedupDeliveredUnlocked(key: String) {
    guard !key.isEmpty else { return }
    var arr: [String] = []
    if let data = try? Data(contentsOf: URL(fileURLWithPath: watchDedupPath())),
       let existing = try? JSONDecoder().decode([String].self, from: data) {
        arr = existing
    }
    if !arr.contains(key) {
        arr.append(key)
        if arr.count > 200 { arr = Array(arr.suffix(200)) }
        let p = watchDedupPath()
        let tmp = p + ".tmp.\(getpid())"
        if let data = try? JSONEncoder().encode(arr) {
            try? data.write(to: URL(fileURLWithPath: tmp))
            rename(tmp, p)
        }
    }
}

func writeLocalNotificationRecord(_ rec: LocalNotificationRecord) -> String {
    let dir = notificationsDirPath()
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = (dir as NSString).appendingPathComponent("\(rec.watchId).json")
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(rec) {
        let tmp = path + ".tmp.\(getpid())"
        try? data.write(to: URL(fileURLWithPath: tmp))
        rename(tmp, path)
    }
    return path
}

func buildWakeupBusMessage(
    watchId: String,
    convId: String,
    conversation: String,
    replyCursor: String,
    elapsedSec: Double,
    replyText: String,
    notificationPath: String
) -> String {
    let cleanTitle = conversation.replacingOccurrences(of: "Gemini – ", with: "")
    let maxBusChars = 4000
    let body: String
    if replyText.count > maxBusChars {
        let head = String(replyText.prefix(maxBusChars))
        body = "\(head)\n... [truncated, full_chars=\(replyText.count), see full_result]"
    } else if replyText.isEmpty {
        body = "(no visible text; viewport may have scrolled — see conv_id)"
    } else {
        body = replyText
    }
    return """
    [gemini-ax:done] watch_id=\(watchId) conv_id=\(convId) cursor=\(replyCursor) elapsed=\(Int(elapsedSec))s
    conversation: \(cleanTitle)
    full_result: \(notificationPath)
    ---
    \(body)
    """
}

/// 投递单条完成通知（先写本地持久化文件，再尝试 bridge bus_send + macOS 通知，带幂等去重）。
func deliverWatchResult(
    watchId: String,
    pid: Int32,
    convId: String,
    conversation: String,
    promptPreview: String,
    baselineCursor: String,
    replyCursor: String,
    replyText: String,
    notifyAgent: String?,
    notifyMac: Bool,
    createdAt: Double,
    emitMac: Bool = true
) -> (busOK: Bool, busSkippedDisabled: Bool, filePath: String, deduped: Bool, error: String?) {
    let now = Date().timeIntervalSince1970
    let elapsed = max(0.0, now - createdAt)
    let dedupKey = (!convId.isEmpty && !replyCursor.isEmpty)
        ? "\(notifyAgent ?? "_")|\(convId)|\(replyCursor)"
        : ""

    let alreadyDelivered: Bool = withWatchesLock { isDedupDeliveredUnlocked(key: dedupKey) }

    var rec = LocalNotificationRecord(
        watchId: watchId,
        pid: pid,
        convId: convId,
        conversation: conversation,
        promptPreview: promptPreview,
        baselineCursor: baselineCursor,
        replyCursor: replyCursor,
        text: replyText,
        notifyAgent: notifyAgent,
        createdAt: createdAt,
        completedAt: now,
        elapsedSec: elapsed,
        deliveredVia: ["file"],
        busDelivered: false,
        deduped: alreadyDelivered,
        acked: false
    )
    let filePath = writeLocalNotificationRecord(rec)

    if alreadyDelivered {
        return (true, false, filePath, true, nil)
    }

    var busOK = true
    var busSkippedDisabled = false
    var lastErr: String? = nil

    if let agent = notifyAgent, !agent.isEmpty {
        let cfg = resolveBridgeConfig(args: args)
        if !cfg.enabled {
            busOK = false
            busSkippedDisabled = true
            lastErr = "bridge_disabled (saved to local inbox)"
        } else {
            let msg = buildWakeupBusMessage(
                watchId: watchId,
                convId: convId,
                conversation: conversation,
                replyCursor: replyCursor,
                elapsedSec: elapsed,
                replyText: replyText,
                notificationPath: filePath
            )
            let resp = bridgeSubmit(
                queueDir: cfg.queueDir,
                action: "bus_send",
                params: [
                    "from": "gemini-ax",
                    "to": agent,
                    "prompt": msg
                ],
                timeoutSec: 15.0
            )
            if (resp["ok"] as? Bool) == true {
                busOK = true
                rec.deliveredVia.append("bus")
                rec.busDelivered = true
            } else {
                busOK = false
                lastErr = (resp["error"] as? String) ?? "bus_send failed"
            }
        }
    }

    if emitMac && notifyMac {
        let cleanTitle = conversation.replacingOccurrences(of: "Gemini – ", with: "")
        let preview = String(replyText.prefix(200))
        notifyMacOS(title: "Gemini 已完成", body: preview.isEmpty ? cleanTitle : preview)
        rec.deliveredVia.append("macos")
    }

    _ = writeLocalNotificationRecord(rec)
    if busOK || notifyAgent == nil {
        withWatchesLock { markDedupDeliveredUnlocked(key: dedupKey) }
    }
    return (busOK, busSkippedDisabled, filePath, false, lastErr)
}

/// 执行一轮 watch 巡检：无待监听项时零 AX 调用；有待监听项时按 PID 走受信任 worker 查询 state/read。
func runWatchTick(selfPath: String, runQueued: (String, () -> [String: Any]) -> [String: Any]) -> [String: Any] {
    let snapshot: [PendingWatch] = withWatchesLock { loadPendingWatchesUnlocked() }
    let active = snapshot.filter { $0.status == "pending" || $0.status == "delivering" }
    if active.isEmpty {
        return ["ok": true, "checked": 0, "delivered": 0, "pending": 0, "expired": 0]
    }

    let now = Date().timeIntervalSince1970
    var stateByPID: [Int32: [String: Any]] = [:]
    let pendingPIDs = Set(active.filter { $0.status == "pending" }.map { $0.pid })
    for pid in pendingPIDs {
        let qKey = "read_pid_\(pid)"
        let res = runQueued(qKey) {
            execTrustedWorker(selfPath: selfPath, args: ["state", "--pid", "\(pid)"], timeoutSec: 15.0)
        }
        if let outStr = res["stdout"] as? String,
           let data = outStr.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["ok"] as? Bool) == true {
            stateByPID[pid] = obj
        }
    }

    var updated = snapshot
    var deliveredCount = 0
    var expiredCount = 0
    let retryBackoffs: [Double] = [5, 15, 45, 120, 300]

    for idx in updated.indices {
        var w = updated[idx]
        guard w.status == "pending" || w.status == "delivering" else { continue }

        // 1) 重试投递阶段（已有缓存结果，零 AX 调用）
        if w.status == "delivering" {
            if now < w.nextRetryAt { continue }
            let d = deliverWatchResult(
                watchId: w.id,
                pid: w.pid,
                convId: w.convId,
                conversation: w.conversation,
                promptPreview: w.promptPreview,
                baselineCursor: w.baselineCursor,
                replyCursor: w.replyCursor ?? "",
                replyText: w.replyText ?? "",
                notifyAgent: w.notifyAgent,
                notifyMac: false,
                createdAt: w.createdAt,
                emitMac: false
            )
            w.notificationPath = d.filePath
            w.deliveryAttempts += 1
            if d.busOK || d.busSkippedDisabled || w.deliveryAttempts >= retryBackoffs.count {
                w.status = "delivered"
                w.lastError = d.error
                deliveredCount += 1
            } else {
                w.lastError = d.error
                let delay = retryBackoffs[min(w.deliveryAttempts - 1, retryBackoffs.count - 1)]
                w.nextRetryAt = now + delay
            }
            updated[idx] = w
            continue
        }

        // 2) 超时过期判定
        if now - w.createdAt > w.maxWaitSec {
            w.status = "expired"
            w.lastError = "exceeded max_wait_sec (\(Int(w.maxWaitSec))s)"
            expiredCount += 1
            updated[idx] = w
            continue
        }

        // 3) 观测对应 PID 的状态
        guard let st = stateByPID[w.pid] else { continue }
        let curConvID = (st["conv_id"] as? String) ?? ""
        let curTitle = (st["conversation"] as? String) ?? w.conversation
        let generating = (st["generating"] as? Bool) ?? false

        // 如果用户切到了别的会话，绝不强行切回抢会话，仅标记 switchedAway 并等待
        if !w.convId.isEmpty && !curConvID.isEmpty && curConvID != w.convId {
            w.switchedAway = true
            updated[idx] = w
            continue
        }
        w.switchedAway = false

        if generating {
            w.seenGenerating = true
            w.idleStreak = 0
            updated[idx] = w
            continue
        }

        w.idleStreak += 1
        let age = now - w.createdAt
        let readyToCheck = (w.seenGenerating && w.idleStreak >= 2) || (!w.seenGenerating && age >= 6.0 && w.idleStreak >= 2)
        guard readyToCheck else {
            updated[idx] = w
            continue
        }

        // 4) 拉取增量结果（复用 read --detail minimal --since）
        var readArgs = ["read", "--pid", "\(w.pid)", "--detail", "minimal", "--max-chars", "0"]
        if !w.baselineCursor.isEmpty {
            readArgs += ["--since", w.baselineCursor]
        }
        let readRes = runQueued("read_pid_\(w.pid)") {
            execTrustedWorker(selfPath: selfPath, args: readArgs, timeoutSec: 20.0)
        }
        var replyText = ""
        var replyCursor = ""
        var hasNew = false
        if let outStr = readRes["stdout"] as? String,
           let data = outStr.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["ok"] as? Bool) == true {
            replyText = (obj["text"] as? String) ?? ""
            replyCursor = (obj["cursor"] as? String) ?? ""
            hasNew = (obj["has_new"] as? Bool) ?? (!replyText.isEmpty)
        }

        // 若未曾见过 generating 且尚无新回复且仍在 15s 启动宽限期内，继续等
        if !w.seenGenerating && !hasNew && age < 15.0 {
            updated[idx] = w
            continue
        }

        w.replyText = replyText
        w.replyCursor = replyCursor
        let d = deliverWatchResult(
            watchId: w.id,
            pid: w.pid,
            convId: curConvID.isEmpty ? w.convId : curConvID,
            conversation: curTitle,
            promptPreview: w.promptPreview,
            baselineCursor: w.baselineCursor,
            replyCursor: replyCursor,
            replyText: replyText,
            notifyAgent: w.notifyAgent,
            notifyMac: w.notifyMac,
            createdAt: w.createdAt,
            emitMac: true
        )
        w.notificationPath = d.filePath
        w.deliveryAttempts = 1
        if d.busOK || d.busSkippedDisabled || w.notifyAgent == nil {
            w.status = "delivered"
            w.lastError = d.error
            deliveredCount += 1
        } else {
            w.status = "delivering"
            w.lastError = d.error
            w.nextRetryAt = now + retryBackoffs[0]
        }
        updated[idx] = w
    }

    // 持久化：仅保留仍活跃的 pending/delivering（已完成/过期的已写入 notifications/ 归档）
    let remaining = updated.filter { $0.status == "pending" || $0.status == "delivering" }
    withWatchesLock {
        // 合并巡检期间新注册的 watch，避免覆盖并发写入
        let latest = loadPendingWatchesUnlocked()
        let snapIDs = Set(snapshot.map { $0.id })
        let newlyAdded = latest.filter { !snapIDs.contains($0.id) }
        savePendingWatchesUnlocked(remaining + newlyAdded)
    }

    return [
        "ok": true,
        "checked": active.count,
        "delivered": deliveredCount,
        "expired": expiredCount,
        "pending": remaining.count
    ]
}

func loadLocalNotifications(agent: String?, unackedOnly: Bool, limit: Int) -> [[String: Any]] {
    let dir = notificationsDirPath()
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    var recs: [LocalNotificationRecord] = []
    for f in files where f.hasSuffix(".json") && !f.hasPrefix(".") {
        let p = (dir as NSString).appendingPathComponent(f)
        if let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
           let r = try? JSONDecoder().decode(LocalNotificationRecord.self, from: data) {
            if let a = agent, !a.isEmpty, r.notifyAgent != a { continue }
            if unackedOnly && r.acked { continue }
            recs.append(r)
        }
    }
    recs.sort { $0.completedAt > $1.completedAt }
    let capped = limit > 0 ? Array(recs.prefix(limit)) : recs
    return capped.map { r in
        var d: [String: Any] = [
            "watch_id": r.watchId,
            "pid": Int(r.pid),
            "conv_id": r.convId,
            "conversation": r.conversation,
            "prompt_preview": r.promptPreview,
            "reply_cursor": r.replyCursor,
            "text": r.text,
            "elapsed_sec": Int(r.elapsedSec),
            "completed_at": r.completedAt,
            "delivered_via": r.deliveredVia,
            "bus_delivered": r.busDelivered,
            "deduped": r.deduped,
            "acked": r.acked,
            "path": (dir as NSString).appendingPathComponent("\(r.watchId).json")
        ]
        if let a = r.notifyAgent { d["notify_agent"] = a }
        return d
    }
}

func ackLocalNotification(watchId: String) -> Bool {
    let p = (notificationsDirPath() as NSString).appendingPathComponent("\(watchId).json")
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
          var rec = try? JSONDecoder().decode(LocalNotificationRecord.self, from: data) else {
        return false
    }
    rec.acked = true
    _ = writeLocalNotificationRecord(rec)
    return true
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
        if let c = t.conv { a += ["--conv", c] } else { a.append("--current") }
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

// MARK: - 后台 Unix Socket 服务器 (gemini-ax server)

func defaultServerSockPath() -> String {
    if let env = ProcessInfo.processInfo.environment["GEMINI_AX_SOCK"], !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return NSHomeDirectory() + "/.config/gemini-ax/server.sock"
}

func serverPIDPath() -> String {
    NSHomeDirectory() + "/.config/gemini-ax/server.pid"
}

func serverLogPath() -> String {
    NSHomeDirectory() + "/.config/gemini-ax/server.log"
}

func makeSockAddrUn(path: String) -> (sockaddr_un, socklen_t)? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < maxLen else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (i, b) in bytes.enumerated() {
            rawBuf[i] = b
        }
    }
    let len = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
    addr.sun_len = UInt8(len)
    return (addr, len)
}

@discardableResult
func writeAllFD(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return true }
        var sent = 0
        while sent < data.count {
            let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }
}

func readLineFD(_ fd: Int32, maxBytes: Int = 16 * 1024 * 1024) -> Data? {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while out.count < maxBytes {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            return out.isEmpty ? nil : out
        }
        if n == 0 { break }
        if let nl = buf[0..<n].firstIndex(of: 0x0A) {
            out.append(contentsOf: buf[0..<nl])
            return out
        }
        out.append(contentsOf: buf[0..<n])
    }
    return out.isEmpty ? nil : out
}

func socketRequest(sockPath: String, payload: [String: Any], timeoutSec: Double) -> [String: Any]? {
    signal(SIGPIPE, SIG_IGN)
    guard let (addr0, addrLen) = makeSockAddrUn(path: sockPath) else { return nil }
    var addr = addr0
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: Int(max(1.0, ceil(timeoutSec))), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let connRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, addrLen)
        }
    }
    guard connRes == 0 else { return nil }

    guard var reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return nil }
    reqData.append(0x0A)
    guard writeAllFD(fd, reqData) else { return nil }
    guard let respData = readLineFD(fd), !respData.isEmpty else { return nil }
    return try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
}

func pingServer(sockPath: String, timeoutSec: Double = 1.5) -> [String: Any]? {
    guard let resp = socketRequest(sockPath: sockPath, payload: ["op": "ping"], timeoutSec: timeoutSec),
          (resp["ok"] as? Bool) == true else { return nil }
    return resp
}

func startServerDetached(sockPath: String) -> (ok: Bool, status: String, info: [String: Any]?, error: String?) {
    if let info = pingServer(sockPath: sockPath, timeoutSec: 1.0) {
        return (true, "already_running", info, nil)
    }
    guard AXIsProcessTrusted() else {
        return (false, "permission_denied", nil,
                "Accessibility permission not granted for the calling process. Run 'gemini-ax server start' from a trusted Terminal.")
    }
    guard let selfPath = Bundle.main.executablePath ?? CommandLine.arguments.first else {
        return (false, "error", nil, "cannot resolve executable path")
    }
    let cfgDir = NSHomeDirectory() + "/.config/gemini-ax"
    try? FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)
    let logPath = serverLogPath()
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
    }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["server", "run", "--sock", sockPath]
    p.standardInput = FileHandle.nullDevice
    if let fh = FileHandle(forWritingAtPath: logPath) {
        fh.seekToEndOfFile()
        p.standardOutput = fh
        p.standardError = fh
    }
    do {
        try p.run()
    } catch {
        return (false, "error", nil, "failed to spawn server: \(error.localizedDescription)")
    }

    let deadline = CFAbsoluteTimeGetCurrent() + 2.5
    while CFAbsoluteTimeGetCurrent() < deadline {
        usleep(100_000)
        if let info = pingServer(sockPath: sockPath, timeoutSec: 0.5) {
            return (true, "started", info, nil)
        }
    }
    return (false, "timeout", nil, "server spawned (pid \(p.processIdentifier)) but did not respond on \(sockPath); check \(logPath)")
}

func stopServer(sockPath: String) -> (ok: Bool, status: String) {
    var hadServer = false
    if let resp = socketRequest(sockPath: sockPath, payload: ["op": "shutdown"], timeoutSec: 2.0),
       (resp["ok"] as? Bool) == true {
        hadServer = true
    } else if let raw = try? String(contentsOfFile: serverPIDPath(), encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1, kill(pid, 0) == 0 {
        hadServer = true
        _ = kill(pid, SIGTERM)
    }

    let deadline = CFAbsoluteTimeGetCurrent() + 2.5
    while CFAbsoluteTimeGetCurrent() < deadline {
        if pingServer(sockPath: sockPath, timeoutSec: 0.3) == nil { break }
        usleep(100_000)
    }
    unlink(sockPath)
    try? FileManager.default.removeItem(atPath: serverPIDPath())
    return (true, hadServer ? "stopped" : "not_running")
}

/// 服务器内部调用可信子进程执行单次命令（传入 --direct 防止递归代理）。
/// 子进程完整继承服务器进程的 TCC 辅助功能权限，同时隔离单次请求的失败/超时与 AX 状态。
func execTrustedWorker(selfPath: String, args: [String], timeoutSec: Double) -> [String: Any] {
    let t0 = CFAbsoluteTimeGetCurrent()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath)
    p.arguments = ["--direct"] + args
    p.standardInput = FileHandle.nullDevice
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe

    var outData = Data()
    var errData = Data()
    let ioGroup = DispatchGroup()

    do {
        try p.run()
    } catch {
        return [
            "ok": false,
            "exit_code": -1,
            "stdout": "",
            "stderr": "failed to launch worker: \(error.localizedDescription)",
            "timed_out": false,
            "duration_ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        ]
    }

    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }
    ioGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        ioGroup.leave()
    }

    let exitSem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exitSem.signal() }

    var timedOut = false
    if exitSem.wait(timeout: .now() + max(1.0, timeoutSec)) == .timedOut {
        timedOut = true
        p.terminate()
        if exitSem.wait(timeout: .now() + 2.0) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = exitSem.wait(timeout: .now() + 1.0)
        }
    }
    _ = ioGroup.wait(timeout: .now() + 2.0)

    return [
        "ok": true,
        "exit_code": Int(p.terminationStatus),
        "stdout": String(data: outData, encoding: .utf8) ?? "",
        "stderr": String(data: errData, encoding: .utf8) ?? "",
        "timed_out": timedOut,
        "duration_ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    ]
}

func classifyExecQueueKey(_ args: [String]) -> String {
    var target = "default"
    var i = 0
    while i < args.count {
        if args[i] == "--pid", i + 1 < args.count {
            target = "pid:\(args[i + 1])"
            break
        } else if args[i] == "--instance", i + 1 < args.count {
            target = "inst:\(args[i + 1])"
            break
        }
        i += 1
    }
    let sub = args.first(where: { !$0.hasPrefix("-") }) ?? ""
    let isReadOnly: Bool
    switch sub {
    case "state", "list":
        isReadOnly = true
    case "instances":
        isReadOnly = !args.contains("--spawn")
    case "read":
        isReadOnly = !args.contains("--conv") && !args.contains("--expand-thinking")
    default:
        isReadOnly = false
    }
    return "\(isReadOnly ? "read" : "write")_\(target)"
}

func runServerForeground(sockPath: String, allowUntrusted: Bool) -> Never {
    signal(SIGPIPE, SIG_IGN)
    let trusted = AXIsProcessTrusted()
    if !trusted && !allowUntrusted {
        fail(action: "server", error: "Accessibility permission not granted; refusing to start untrusted server. Run from a trusted Terminal.", code: "permission_denied")
    }
    if pingServer(sockPath: sockPath, timeoutSec: 0.8) != nil {
        fail(action: "server", error: "server already running at \(sockPath)", code: "already_running")
    }

    let cfgDir = (sockPath as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)
    chmod(cfgDir, 0o700)
    unlink(sockPath)

    guard let (addr0, addrLen) = makeSockAddrUn(path: sockPath) else {
        fail(action: "server", error: "socket path too long: \(sockPath)")
    }
    var addr = addr0
    let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listenFD >= 0 else {
        fail(action: "server", error: "socket() failed: errno=\(errno)")
    }
    let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(listenFD, sa, addrLen)
        }
    }
    guard bindRes == 0 else {
        close(listenFD)
        fail(action: "server", error: "bind(\(sockPath)) failed: errno=\(errno)")
    }
    chmod(sockPath, 0o600)
    guard listen(listenFD, 64) == 0 else {
        close(listenFD)
        unlink(sockPath)
        fail(action: "server", error: "listen() failed: errno=\(errno)")
    }

    try? "\(getpid())".write(toFile: serverPIDPath(), atomically: true, encoding: .utf8)
    guard let selfPath = Bundle.main.executablePath ?? CommandLine.arguments.first else {
        close(listenFD); unlink(sockPath)
        fail(action: "server", error: "cannot resolve executable path")
    }

    let startedAt = CFAbsoluteTimeGetCurrent()
    let stateLock = NSLock()
    var requestCount = 0
    var activeJobs = 0
    var serialQueues: [String: DispatchQueue] = [:]
    var shuttingDown = false

    func queueFor(_ key: String) -> DispatchQueue {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let q = serialQueues[key] { return q }
        let q = DispatchQueue(label: "gemini-ax.server.\(key)")
        serialQueues[key] = q
        return q
    }

    func shutdownNow() -> Never {
        stateLock.lock()
        shuttingDown = true
        stateLock.unlock()
        close(listenFD)
        unlink(sockPath)
        try? FileManager.default.removeItem(atPath: serverPIDPath())
        exit(0)
    }

    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global())
    sigTermSrc.setEventHandler { shutdownNow() }
    sigTermSrc.resume()
    let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global())
    sigIntSrc.setEventHandler { shutdownNow() }
    sigIntSrc.resume()

    print("[\(ISO8601DateFormatter().string(from: Date()))] gemini-ax server listening on \(sockPath) (pid=\(getpid()), trusted=\(trusted))")
    fflush(stdout)

    // 后台异步完成监听器：无 pending_notifications 时零 AX 开销；有待通知项时每 2.5s 巡检一次
    let watcherQueue = DispatchQueue(label: "gemini-ax.server.watcher")
    watcherQueue.async {
        while true {
            stateLock.lock()
            let stopping = shuttingDown
            stateLock.unlock()
            if stopping { break }
            if activePendingWatchCount() > 0 {
                _ = runWatchTick(selfPath: selfPath) { qKey, work in
                    var out: [String: Any] = [:]
                    queueFor(qKey).sync { out = work() }
                    return out
                }
            }
            usleep(2_500_000)
        }
    }

    let connIOQueue = DispatchQueue(label: "gemini-ax.server.conn", attributes: .concurrent)

    while true {
        let clientFD = accept(listenFD, nil, nil)
        if clientFD < 0 {
            if errno == EINTR { continue }
            stateLock.lock()
            let stopping = shuttingDown
            stateLock.unlock()
            if stopping { break }
            usleep(50_000)
            continue
        }

        connIOQueue.async {
            defer { close(clientFD) }
            var tv = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            func sendJSON(_ obj: [String: Any]) {
                guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
                data.append(0x0A)
                _ = writeAllFD(clientFD, data)
            }

            guard let line = readLineFD(clientFD),
                  let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let op = req["op"] as? String else {
                sendJSON(["ok": false, "error": "invalid JSON request"])
                return
            }

            switch op {
            case "ping":
                stateLock.lock()
                let reqs = requestCount
                let act = activeJobs
                stateLock.unlock()
                sendJSON([
                    "ok": true,
                    "pid": Int(getpid()),
                    "trusted": AXIsProcessTrusted(),
                    "uptime_sec": Int(CFAbsoluteTimeGetCurrent() - startedAt),
                    "requests": reqs,
                    "active": act,
                    "pending_watches": activePendingWatchCount(),
                    "sock": sockPath,
                    "version": C.version
                ])

            case "shutdown":
                sendJSON(["ok": true, "status": "stopping"])
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    shutdownNow()
                }

            case "exec":
                guard let workerArgs = req["args"] as? [String], !workerArgs.isEmpty else {
                    sendJSON(["ok": false, "error": "missing args array"])
                    return
                }
                let timeoutSec = (req["timeout_sec"] as? Double)
                    ?? (req["timeout_sec"] as? NSNumber)?.doubleValue
                    ?? 60.0
                stateLock.lock()
                requestCount += 1
                activeJobs += 1
                stateLock.unlock()
                defer {
                    stateLock.lock()
                    activeJobs -= 1
                    stateLock.unlock()
                }

                let qKey = classifyExecQueueKey(workerArgs)
                let q = queueFor(qKey)
                var result: [String: Any] = [:]
                q.sync {
                    result = execTrustedWorker(selfPath: selfPath, args: workerArgs, timeoutSec: timeoutSec)
                }
                sendJSON(result)

            default:
                sendJSON(["ok": false, "error": "unknown op: \(op)"])
            }
        }
    }
    shutdownNow()
}

func emitJSONDict(_ d: [String: Any], exitCode: Int32 = 0) -> Never {
    if let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    } else {
        print("{\"ok\":false,\"error\":\"json encode failed\"}")
    }
    fflush(stdout)
    exit(exitCode)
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
    var currentConv = false   // 显式允许发送到当前会话（避免误发到用户正在用的会话）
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
    var direct = false        // 跳过 server.sock 代理，直接在当前进程执行 AX
    var sockPath: String?     // 自定义 server.sock 路径
    var allowUntrusted = false // 仅调试用：允许在无 AX 权限时启动 server
    // 网桥/文件桥可选增强参数
    var bridgeEnabledOverride: Bool? = nil // --bridge / --no-bridge
    var queue: String?        // --queue <dir|default>
    var cmd: String?          // --cmd <shell cmd>
    var cwd: String?          // --cwd <dir>
    var url: String?          // --url <http url>
    var method: String?       // --method GET|POST|...
    var body: String?         // --body <str>
    var outFile: String?      // --out <path>
    var host: String?         // --host <ssh host>
    var toAgent: String?      // --to <agent>
    var fromAgent: String?    // --from <name>
    var agentName: String?    // --agent <name>
    var actionName: String?   // --action <bridge action>
    var paramsJSON: String?   // --params <json object>
    var ttlSec: Double?       // --ttl <sec>
    var noClaim = false       // --no-claim
    // watch / inbox 参数
    var convIDArg: String?    // --conv-id <sidebar.conversation.c_...>
    var ackID: String?        // --ack <watch_id>
    var unackedOnly = false   // --unacked
    var positionalRest: [String] = []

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
        case "--current": a.currentConv = true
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
        case "--direct": a.direct = true
        case "--sock": a.sockPath = val()
        case "--allow-untrusted": a.allowUntrusted = true
        case "--no-bridge": a.bridgeEnabledOverride = false
        case "--bridge": a.bridgeEnabledOverride = true
        case "--queue": a.queue = val()
        case "--cmd": a.cmd = val()
        case "--cwd": a.cwd = val()
        case "--url": a.url = val()
        case "--method": a.method = val()
        case "--body": a.body = val()
        case "--out": a.outFile = val()
        case "--host": a.host = val()
        case "--to": a.toAgent = val()
        case "--from": a.fromAgent = val()
        case "--agent": a.agentName = val()
        case "--action": a.actionName = val()
        case "--params": a.paramsJSON = val()
        case "--ttl": a.ttlSec = Double(val())
        case "--no-claim": a.noClaim = true
        case "--conv-id": a.convIDArg = val()
        case "--ack": a.ackID = val()
        case "--unacked": a.unackedOnly = true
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
    a.positionalRest = positional
    if a.text == nil, let p = positional.first { a.text = p }
    return a
}

func usage() -> Never {
    print("""
    gemini-ax — 无焦点驱动 Gemini 桌面客户端

    USAGE
      gemini-ax server start|stop|status|restart    管理后台可信 Unix socket 服务器
      gemini-ax instances [--spawn]                 列出所有 Gemini 实例（或启动新实例）
      gemini-ax list [--query Q] [--limit N]        列出/过滤侧栏会话
      gemini-ax recommend --query <提示词|关键词> [--limit N]  推荐相关会话
      gemini-ax state                               当前状态（模式/模型/思考强度/是否生成中）
      gemini-ax switch --conv <标题|id>             切换会话
      gemini-ax read [--conv X] [--limit N] [--since C] [--detail minimal|normal|full] [--max-chars N]
      gemini-ax delete --conv <标题|id> [-y]        删除会话（-y 跳过二次确认；已知不生效，见 README）

    ASYNC WAKEUP
      gemini-ax send --text "..." --notify <agent>  发送后不等待，完成时自动唤醒该 agent
      gemini-ax watch [list|add|tick|cancel]        查看/管理后台完成监听
      gemini-ax inbox [--agent X] [--unacked] [--ack ID]  读取已投递的完成通知

    BRIDGE（可选增强，默认开启）
      gemini-ax bridge status|exec|http|ssh|bus|raw|gc
      gemini-ax --no-bridge ...                     本次禁用网桥增强
      gemini-ax config bridge on|off                持久化开关（~/.config/gemini-ax/config.json）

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
      --conv <标题|id>     目标会话（与 --new / --current 三选一，必须显式指定）
      --current            显式发送到当前活跃会话
      --text <内容>        要发送的文本
      --file <路径>        从文件读取内容（与 --text 二选一）
      --mode task|chat     先切到指定模式
      --model <关键词>     先选模型
      --thinking <级别>    先设思考强度
      --new                先新建会话
      --no-submit          只注入不发送
      --wait               发送后等待生成完成（ask 默认开启）
      --timeout <秒>       等待上限，默认 300
      --notify <agent>     完成后唤醒该 agent（send 为异步监听，ask 为完成时通知）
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

// 非单实例 AX 命令先分发：保证 server / daemon / schedule / unschedule / tick / instances 绝不误触主实例锁
let resolvedSockPath = args.sockPath ?? defaultServerSockPath()

switch args.sub {
case "watch":
    let wSub = (args.positionalRest.first ?? "list").lowercased()
    switch wSub {
    case "list":
        let list = withWatchesLock { loadPendingWatchesUnlocked() }
        let rows: [[String: Any]] = list.map { w in
            var d: [String: Any] = [
                "watch_id": w.id,
                "pid": Int(w.pid),
                "conv_id": w.convId,
                "conversation": w.conversation,
                "baseline_cursor": w.baselineCursor,
                "status": w.status,
                "seen_generating": w.seenGenerating,
                "idle_streak": w.idleStreak,
                "switched_away": w.switchedAway,
                "delivery_attempts": w.deliveryAttempts,
                "created_at": w.createdAt,
                "max_wait_sec": Int(w.maxWaitSec),
                "notify_mac": w.notifyMac
            ]
            if let a = w.notifyAgent { d["notify_agent"] = a }
            if let e = w.lastError { d["last_error"] = e }
            return d
        }
        emitJSONDict([
            "ok": true,
            "action": "watch",
            "sub": "list",
            "count": rows.count,
            "watches": rows
        ], exitCode: 0)
    case "add":
        guard args.notify != nil || args.notifyMac else {
            fail(action: "watch", error: "usage: gemini-ax watch add --notify <agent> [--notify-mac] [--pid PID] [--conv-id ID] [--since CURSOR]")
        }
        let targetPID: Int32
        if let p = args.pid {
            targetPID = p
        } else if let first = runningGeminiApps().first {
            targetPID = first.processIdentifier
        } else {
            fail(action: "watch", error: "no running Gemini.app instance found (pass --pid)")
        }
        let w = registerWatch(
            pid: targetPID,
            convId: args.convIDArg ?? "",
            conversation: args.conv ?? "",
            baselineCursor: args.since ?? "",
            promptPreview: args.text ?? "",
            notifyAgent: args.notify,
            notifyMac: args.notifyMac,
            maxWaitSec: args.timeout != 300 ? args.timeout : 1800.0,
            seenGenerating: false
        )
        emitJSONDict([
            "ok": true,
            "action": "watch",
            "sub": "add",
            "watch_id": w.id,
            "pid": Int(w.pid),
            "conv_id": w.convId,
            "notify_agent": w.notifyAgent ?? "",
            "notify_mac": w.notifyMac
        ], exitCode: 0)
    case "cancel":
        guard let wid = args.id ?? (args.positionalRest.count >= 2 ? args.positionalRest[1] : nil), !wid.isEmpty else {
            fail(action: "watch", error: "usage: gemini-ax watch cancel --id <watch_id>")
        }
        var removed = false
        withWatchesLock {
            var list = loadPendingWatchesUnlocked()
            let before = list.count
            list.removeAll { $0.id == wid }
            removed = list.count < before
            if removed { savePendingWatchesUnlocked(list) }
        }
        emitJSONDict(["ok": removed, "action": "watch", "sub": "cancel", "watch_id": wid, "removed": removed], exitCode: removed ? 0 : 1)
    case "tick":
        guard let selfPath = Bundle.main.executablePath ?? CommandLine.arguments.first else {
            fail(action: "watch", error: "cannot resolve executable path")
        }
        let res = runWatchTick(selfPath: selfPath) { _, work in work() }
        var payload = res
        payload["action"] = "watch"
        payload["sub"] = "tick"
        emitJSONDict(payload, exitCode: 0)
    default:
        fail(action: "watch", error: "usage: gemini-ax watch <list|add|cancel|tick> ...")
    }

case "inbox":
    if let ackId = args.ackID, !ackId.isEmpty {
        let ok = ackLocalNotification(watchId: ackId)
        emitJSONDict(["ok": ok, "action": "inbox", "acked": ok, "watch_id": ackId], exitCode: ok ? 0 : 1)
    }
    let agentFilter = args.agentName ?? args.notify
    let items = loadLocalNotifications(agent: agentFilter, unackedOnly: args.unackedOnly, limit: args.limit > 0 ? args.limit : 20)
    emitJSONDict([
        "ok": true,
        "action": "inbox",
        "count": items.count,
        "notifications": items
    ], exitCode: 0)

case "config":
    let sub1 = (args.positionalRest.first ?? "show").lowercased()
    var cfg = loadAppConfig()
    switch sub1 {
    case "show":
        let eff = resolveBridgeConfig(args: args)
        let hb = bridgeHeartbeat(queueDir: eff.queueDir)
        emitJSONDict([
            "ok": true,
            "action": "config",
            "config_path": appConfigPath(),
            "bridge": [
                "enabled": eff.enabled,
                "available": hb.alive,
                "queue_dir": eff.queueDir,
                "extra_queues": eff.extraQueues,
                "default_timeout_sec": Int(eff.defaultTimeoutSec),
                "stale_outbox_ttl_sec": Int(eff.staleOutboxTTLSec)
            ]
        ], exitCode: 0)
    case "bridge":
        let sub2 = (args.positionalRest.count >= 2 ? args.positionalRest[1] : "show").lowercased()
        if ["on", "true", "1", "enable"].contains(sub2) {
            cfg.bridge.enabled = true
            saveAppConfig(cfg)
            emitJSONDict(["ok": true, "action": "config", "bridge_enabled": true, "config_path": appConfigPath()], exitCode: 0)
        } else if ["off", "false", "0", "disable"].contains(sub2) {
            cfg.bridge.enabled = false
            saveAppConfig(cfg)
            emitJSONDict(["ok": true, "action": "config", "bridge_enabled": false, "config_path": appConfigPath()], exitCode: 0)
        } else if sub2 == "queue", args.positionalRest.count >= 3 {
            cfg.bridge.queueDir = normalizeQueueAlias(args.positionalRest[2])
            saveAppConfig(cfg)
            emitJSONDict(["ok": true, "action": "config", "queue_dir": cfg.bridge.queueDir, "config_path": appConfigPath()], exitCode: 0)
        } else {
            fail(action: "config", error: "usage: gemini-ax config [show | bridge on|off | bridge queue <path|default>]")
        }
    default:
        fail(action: "config", error: "usage: gemini-ax config [show | bridge on|off | bridge queue <path|default>]")
    }

case "bridge":
    let bCfg = resolveBridgeConfig(args: args)
    let bSub = (args.positionalRest.first ?? "status").lowercased()
    if bSub == "status" {
        let hb = bridgeHeartbeat(queueDir: bCfg.queueDir)
        var payload: [String: Any] = [
            "ok": true,
            "action": "bridge",
            "sub": "status",
            "enabled": bCfg.enabled,
            "available": hb.alive,
            "queue_dir": bCfg.queueDir,
            "extra_queues": bCfg.extraQueues,
            "counts": bridgeQueueCounts(queueDir: bCfg.queueDir)
        ]
        if let info = hb.info {
            payload["daemon"] = [
                "pid": info["pid"] ?? 0,
                "version": info["version"] ?? "",
                "workers": info["workers"] ?? 0,
                "jobs_handled": info["jobs_handled"] ?? 0,
                "actions": info["actions"] ?? []
            ]
        }
        emitJSONDict(payload, exitCode: 0)
    }
    guard bCfg.enabled else {
        fail(action: "bridge", error: "bridge enhancement is disabled (re-enable via 'gemini-ax config bridge on' or --bridge)", code: "bridge_disabled")
    }
    let bTimeout = args.timeout != 300 ? args.timeout : bCfg.defaultTimeoutSec
    switch bSub {
    case "exec":
        guard let cmd = args.cmd, !cmd.isEmpty else {
            fail(action: "bridge", error: "usage: gemini-ax bridge exec --cmd '<shell>' [--cwd DIR] [--queue DIR]")
        }
        var params: [String: Any] = ["command": cmd]
        if let cwd = args.cwd, !cwd.isEmpty { params["cwd"] = cwd }
        let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "local_exec", params: params, timeoutSec: bTimeout)
        emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
    case "http":
        guard let url = args.url, !url.isEmpty else {
            fail(action: "bridge", error: "usage: gemini-ax bridge http --url URL [--method GET] [--body STR] [--out FILE]")
        }
        var params: [String: Any] = ["url": url, "method": (args.method ?? "GET").uppercased()]
        if let body = args.body { params["body"] = body }
        if let outFile = args.outFile { params["out_file"] = outFile }
        let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "http_request", params: params, timeoutSec: bTimeout)
        emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
    case "ssh":
        guard let host = args.host, !host.isEmpty, let cmd = args.cmd, !cmd.isEmpty else {
            fail(action: "bridge", error: "usage: gemini-ax bridge ssh --host HOST --cmd '<cmd>'")
        }
        let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "ssh_exec", params: ["host": host, "command": cmd], timeoutSec: bTimeout)
        emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
    case "bus":
        let op = (args.positionalRest.count >= 2 ? args.positionalRest[1] : "status").lowercased()
        switch op {
        case "send":
            guard let to = args.toAgent, !to.isEmpty else {
                fail(action: "bridge", error: "usage: gemini-ax bridge bus send --to AGENT --text '...' [--from NAME] [--wait]")
            }
            let promptText = args.text ?? (args.positionalRest.count >= 3 ? args.positionalRest[2] : "")
            guard !promptText.isEmpty else {
                fail(action: "bridge", error: "missing --text for bus send")
            }
            var params: [String: Any] = [
                "from": args.fromAgent ?? "gemini-ax",
                "to": to,
                "prompt": promptText,
                "wait": args.wait
            ]
            if let cwd = args.cwd { params["cwd"] = cwd }
            if args.wait { params["wait_sec"] = Int(bTimeout) }
            let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "bus_send", params: params, timeoutSec: bTimeout)
            emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
        case "recv":
            guard let agent = args.agentName ?? args.toAgent, !agent.isEmpty else {
                fail(action: "bridge", error: "usage: gemini-ax bridge bus recv --agent AGENT [--limit N] [--no-claim]")
            }
            let params: [String: Any] = [
                "agent": agent,
                "claim": !args.noClaim,
                "limit": args.limit > 0 ? args.limit : 10
            ]
            let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "bus_recv", params: params, timeoutSec: min(30.0, bTimeout))
            emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
        case "reply":
            guard let mid = args.id, !mid.isEmpty else {
                fail(action: "bridge", error: "usage: gemini-ax bridge bus reply --id MSG_ID --text '...' [--from NAME]")
            }
            let outText = args.text ?? ""
            let params: [String: Any] = [
                "message_id": mid,
                "from": args.fromAgent ?? "gemini-ax",
                "status": "completed",
                "output": outText
            ]
            let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: "bus_reply", params: params, timeoutSec: min(30.0, bTimeout))
            emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
        default:
            fail(action: "bridge", error: "usage: gemini-ax bridge bus <send|recv|reply> ...")
        }
    case "raw":
        guard let act = args.actionName, !act.isEmpty else {
            fail(action: "bridge", error: "usage: gemini-ax bridge raw --action NAME [--params '{...}'] [--queue DIR]")
        }
        var params: [String: Any] = [:]
        if let pj = args.paramsJSON, !pj.isEmpty {
            guard let d = pj.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                fail(action: "bridge", error: "invalid --params JSON object")
            }
            params = parsed
        }
        let resp = bridgeSubmit(queueDir: bCfg.queueDir, action: act, params: params, timeoutSec: bTimeout)
        emitJSONDict(resp, exitCode: (resp["ok"] as? Bool) == true ? 0 : 1)
    case "gc":
        let ttl = args.ttlSec ?? bCfg.staleOutboxTTLSec
        let resp = bridgeGC(queueDir: bCfg.queueDir, ttlSec: ttl, dryRun: args.dryRun)
        emitJSONDict(resp, exitCode: 0)
    default:
        fail(action: "bridge", error: "usage: gemini-ax bridge <status|exec|http|ssh|bus|raw|gc> ...")
    }

case "server":
    let cmd = (args.text ?? "status").lowercased()
    switch cmd {
    case "run":
        runServerForeground(sockPath: resolvedSockPath, allowUntrusted: args.allowUntrusted)
    case "start":
        let r = startServerDetached(sockPath: resolvedSockPath)
        if !r.ok {
            fail(action: "server", error: r.error ?? "failed to start server", code: r.status)
        }
        var payload: [String: Any] = [
            "ok": true,
            "action": "server",
            "status": r.status,
            "sock": resolvedSockPath
        ]
        if let info = r.info {
            if let pid = info["pid"] { payload["pid"] = pid }
            if let tr = info["trusted"] { payload["trusted"] = tr }
            if let up = info["uptime_sec"] { payload["uptime_sec"] = up }
        }
        emitJSONDict(payload, exitCode: 0)
    case "status":
        let bCfg = resolveBridgeConfig(args: args)
        let hb = bridgeHeartbeat(queueDir: bCfg.queueDir)
        if let info = pingServer(sockPath: resolvedSockPath, timeoutSec: 1.5) {
            var payload = info
            payload["action"] = "server"
            payload["running"] = true
            payload["bridge_enabled"] = bCfg.enabled
            payload["bridge_available"] = hb.alive
            emitJSONDict(payload, exitCode: 0)
        } else {
            emitJSONDict([
                "ok": true,
                "action": "server",
                "running": false,
                "sock": resolvedSockPath,
                "caller_trusted": AXIsProcessTrusted(),
                "bridge_enabled": bCfg.enabled,
                "bridge_available": hb.alive
            ], exitCode: 0)
        }
    case "stop":
        let r = stopServer(sockPath: resolvedSockPath)
        emitJSONDict([
            "ok": r.ok,
            "action": "server",
            "status": r.status,
            "sock": resolvedSockPath
        ], exitCode: r.ok ? 0 : 1)
    case "restart":
        _ = stopServer(sockPath: resolvedSockPath)
        let r = startServerDetached(sockPath: resolvedSockPath)
        if !r.ok {
            fail(action: "server", error: r.error ?? "failed to restart server", code: r.status)
        }
        var payload: [String: Any] = [
            "ok": true,
            "action": "server",
            "status": "restarted",
            "sock": resolvedSockPath
        ]
        if let info = r.info {
            if let pid = info["pid"] { payload["pid"] = pid }
            if let tr = info["trusted"] { payload["trusted"] = tr }
        }
        emitJSONDict(payload, exitCode: 0)
    default:
        fail(action: "server", error: "usage: gemini-ax server <start|stop|status|restart|run>")
    }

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

// 透明代理到后台可信服务器：解决无 AX 权限调用方（如 Electron/Antigravity/launchd）失败与并发排队问题
let directEnv = ProcessInfo.processInfo.environment["GEMINI_AX_DIRECT"] == "1"
if !args.direct && !directEnv {
    var forwardArgs: [String] = []
    let rawArgs = Array(CommandLine.arguments.dropFirst())
    var fi = 0
    while fi < rawArgs.count {
        if rawArgs[fi] == "--sock" {
            fi += 2
            continue
        }
        forwardArgs.append(rawArgs[fi])
        fi += 1
    }
    let proxyTimeout: Double = (args.sub == "ask" || args.wait) ? max(args.timeout + 30.0, 60.0) : 45.0
    let reqPayload: [String: Any] = [
        "op": "exec",
        "args": forwardArgs,
        "timeout_sec": proxyTimeout
    ]

    func emitProxied(_ resp: [String: Any]) -> Never {
        let stdoutStr = resp["stdout"] as? String ?? ""
        let stderrStr = resp["stderr"] as? String ?? ""
        let exitCode = (resp["exit_code"] as? Int) ?? ((resp["ok"] as? Bool) == true ? 0 : 1)
        if !stdoutStr.isEmpty {
            _ = writeAllFD(STDOUT_FILENO, Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            _ = writeAllFD(STDERR_FILENO, Data(stderrStr.utf8))
        }
        exit(Int32(exitCode))
    }

    if let resp = socketRequest(sockPath: resolvedSockPath, payload: reqPayload, timeoutSec: proxyTimeout + 5.0),
       resp["stdout"] != nil {
        emitProxied(resp)
    }

    // 服务器未运行：若当前进程有 AX 权限且未禁用自动拉起，则后台拉起可信服务器后走代理；
    // 若当前进程无 AX 权限，则给出明确指引（绝不拉起无权限的废服务器）。
    if !AXIsProcessTrusted() {
        fail(action: args.sub,
             error: "Accessibility permission not granted for the calling process, and gemini-ax server is not running. Start it once from a trusted Terminal: gemini-ax server start",
             code: "server_not_running")
    }
    if ProcessInfo.processInfo.environment["GEMINI_AX_NO_AUTOSTART"] != "1" {
        let started = startServerDetached(sockPath: resolvedSockPath)
        if started.ok,
           let resp = socketRequest(sockPath: resolvedSockPath, payload: reqPayload, timeoutSec: proxyTimeout + 5.0),
           resp["stdout"] != nil {
            emitProxied(resp)
        }
    }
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
    fail(action: args.sub, error: "Accessibility permission not granted for the calling process", code: "permission_denied")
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
    let swRes = withAXLock(action: "switch") { resolveConversationTarget(q) }
    if swRes.id == nil { failTargetResolution(action: "switch", query: q, swRes) }
    guard switchConversation(q) else { fail(action: "switch", error: "conversation not found: \(q)") }
    out.conversation = withAXLock(action: "switch") { axWindow().map { axStr($0, kAXTitleAttribute) } ?? "" }
    out.ok = true

case "recommend":
    // 推荐相关会话：按查询词与标题的轻量重合度 + 最近使用排序
    let q = args.query ?? args.conv ?? args.text ?? ""
    let recs = withAXLock(action: "recommend") { recommendConversations(q, limit: args.limit > 0 ? args.limit : 5) }
    out.recommendations = recs
    out.total = recs.count
    out.ok = true

case "delete":
    guard let q = args.conv ?? args.text else {
        fail(action: "delete", error: "missing --conv <标题|id>")
    }
    acquireSessionLock(action: "delete")
    let delRes = withAXLock(action: "delete") { resolveConversationTarget(q) }
    if delRes.id == nil { failTargetResolution(action: "delete", query: q, delRes) }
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
        let rdRes = withAXLock(action: "read") { resolveConversationTarget(q) }
        if rdRes.id == nil { failTargetResolution(action: "read", query: q, rdRes) }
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

    // 目标会话必须显式指定且唯一：--conv <id|标题> / --new / --current
    // 防止 agent 忘记复用（反复新建）或把提示词发到错误的会话（误发到用户当前会话）。
    let targetFlags = [args.conv != nil, args.newChat, args.currentConv].filter { $0 }.count
    if targetFlags == 0 {
        // 无参数调用：返回推荐会话（按提示词与标题的轻量重合度打分），不自动发送
        let recs = withAXLock(action: args.sub) { recommendConversations(text, limit: 5) }
        var o = Out()
        o.action = args.sub
        o.ok = false
        o.code = "target_required"
        o.error = "conversation target required: pass --conv <id|title> to reuse an existing conversation, --new to start a new one, or --current to explicitly send to the active conversation"
        o.recommendations = recs
        o.emit()
    }
    if targetFlags > 1 {
        var o = Out()
        o.action = args.sub
        o.ok = false
        o.code = "conflicting_target"
        o.error = "conflicting conversation targets: --conv, --new and --current are mutually exclusive"
        o.emit()
    }
    if let q = args.conv {
        let r = withAXLock(action: args.sub) { resolveConversationTarget(q) }
        if r.id == nil { failTargetResolution(action: args.sub, query: q, r) }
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
        let r = withAXLock(action: args.sub) { resolveConversationTarget(q) }
        if r.id == nil { failTargetResolution(action: args.sub, query: q, r) }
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
            out.conversation = withAXLock(action: args.sub) { axWindow().map { axStr($0, kAXTitleAttribute) } ?? "" }
            let curCid = withAXLock(action: args.sub) { currentConvID() }
            out.convID = curCid
            if args.notify != nil || args.notifyMac {
                let w = registerWatch(
                    pid: app.processIdentifier,
                    convId: curCid,
                    conversation: out.conversation ?? "",
                    baselineCursor: baselineCursor ?? "",
                    promptPreview: text,
                    notifyAgent: args.notify,
                    notifyMac: args.notifyMac,
                    maxWaitSec: max(1800.0, args.timeout),
                    seenGenerating: true
                )
                out.watchID = w.id
                out.error = "timeout waiting for completion; partial output captured; async watch registered (\(w.id))"
            } else {
                out.error = "timeout waiting for completion; partial output captured"
            }
            out.ok = false
            out.emit()
        }
        if replyText.isEmpty { out.error = "no new visible transcript text (virtualized viewport may have scrolled)" }
    }
    out.conversation = withAXLock(action: args.sub) { axWindow().map { axStr($0, kAXTitleAttribute) } ?? "" }
    let curCid = withAXLock(action: args.sub) { currentConvID() }
    out.convID = curCid

    // 完成通知：send (fire-and-forget) 注册异步监听由 server 完成后唤醒；ask 同步完成后立即持久化并去重投递
    if !isAsk && !args.wait {
        if args.notify != nil || args.notifyMac {
            let w = registerWatch(
                pid: app.processIdentifier,
                convId: curCid,
                conversation: out.conversation ?? "",
                baselineCursor: baselineCursor ?? "",
                promptPreview: text,
                notifyAgent: args.notify,
                notifyMac: args.notifyMac,
                maxWaitSec: args.timeout != 300 ? args.timeout : 1800.0,
                seenGenerating: false
            )
            out.watchID = w.id
        }
    } else if args.notify != nil || args.notifyMac {
        let d = deliverWatchResult(
            watchId: makeWatchID(),
            pid: app.processIdentifier,
            convId: curCid,
            conversation: out.conversation ?? "",
            promptPreview: text,
            baselineCursor: baselineCursor ?? "",
            replyCursor: out.cursor ?? "",
            replyText: out.text ?? "",
            notifyAgent: args.notify,
            notifyMac: args.notifyMac,
            createdAt: Date().timeIntervalSince1970 - (out.elapsedSec ?? 0),
            emitMac: true
        )
        out.notificationPath = d.filePath
    }

    out.ok = true

default:
    fail(action: args.sub, error: "unknown subcommand: \(args.sub)")
}

out.emit()
