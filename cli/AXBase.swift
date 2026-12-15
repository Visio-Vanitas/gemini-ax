// AXBase.swift — macOS Accessibility (AXUIElement) 底层原语与多实例管理
//
// 关键约束：
// 1. 全程禁止调用 activate()，仅通过 AXUIElementSetAttributeValue / AXPerformAction 后台操作。
// 2. 窗口查找优先 kAXMainWindow，再回退 kAXWindows（实测 AXWindows 在后台常返回空数组）。
// 3. 所有主内容遍历必须设置深度/节点上限并跳过侧栏，防止 85+ 会话行导致遍历从 0.1s 退化到 29s。
// 4. 必须设置 AXUIElementSetMessagingTimeout，否则大树遍历会静默丢失子树。

import Cocoa
import ApplicationServices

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

