// Controls.swift — 模式（chat/task）、模型与思考强度控制
//
// 关键约束：
// - AXPress 返回值不可信（可能报 -25205 却成功，或报 0 却未生效），所有切换动作必须回读状态验证。
// - 模式切换器仅在空白新会话且非生成状态下可用；思考强度仅部分模型变体暴露。

import Cocoa
import ApplicationServices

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

