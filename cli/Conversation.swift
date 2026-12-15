// Conversation.swift — 侧栏会话列举、切换、会话推荐与会话↔模型持久化映射
//
// 职责：
// - 扫描侧栏会话行（sidebar.conversation.c_*）并支持按标题/ID 过滤与切换。
// - 提供 recommend/目标解析评分逻辑，以及 ~/.config/gemini-ax/conv_models.json 映射维护。

import Cocoa
import ApplicationServices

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

