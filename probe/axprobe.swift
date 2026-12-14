// axprobe — Gemini 桌面端 AX 控件完整探查器
//
// 用法:
//   axprobe tree     [--depth N] [--json]   完整 AX 树
//   axprobe controls [--json]               所有可交互控件（含全部属性）
//   axprobe dump <selector>                 单个元素全属性（selector: #identifier / role / desc=xxx）
//   axprobe popover <#id|desc> [--dump]     点开菜单/弹窗并抓取内容
//   axprobe state                           当前窗口状态摘要
//
// 设计约束:
//   - 全程不抢焦点：只用 AXUIElement 读写 + AXPress，不调用 activate()
//   - 必须设置 messaging timeout，否则大树上会静默丢子树
//   - 只读探查，不做破坏性操作（popover 打开后会尝试 Escape 关闭）

import Cocoa
import ApplicationServices

// MARK: - 配置

struct Cfg {
    var bundleID = "com.google.GeminiMacOS"
    var timeoutSec: Float = 8.0
    var maxDepth = 64
    var maxNodes = 60000
}

var cfg = Cfg()

// MARK: - AX 基础

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
    return v as AnyObject?
}

func axStr(_ el: AXUIElement, _ name: String) -> String? {
    axAttr(el, name) as? String
}

func axAttrs(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyAttributeNames(el, &names) == .success else { return [] }
    return (names as? [String]) ?? []
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
    return (names as? [String]) ?? []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    if let a = axAttr(el, kAXChildrenAttribute) as? [AXUIElement], !a.isEmpty { return a }
    if let a = axAttr(el, kAXVisibleChildrenAttribute) as? [AXUIElement], !a.isEmpty { return a }
    return []
}

func geminiApp() -> (NSRunningApplication, AXUIElement)? {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == cfg.bundleID }) else {
        return nil
    }
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(el, cfg.timeoutSec)
    return (app, el)
}

/// 根元素：AXWindows 可能为空，需要回退
func roots(_ appEl: AXUIElement) -> [AXUIElement] {
    if let wins = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !wins.isEmpty { return wins }
    if let fw = axAttr(appEl, kAXFocusedWindowAttribute) as! AXUIElement? { return [fw] }
    return axChildren(appEl)
}

// MARK: - 元素描述

struct ElementSnapshot {
    var role: String = ""
    var subrole: String = ""
    var identifier: String = ""
    var description: String = ""
    var title: String = ""
    var valuePreview: String = ""
    var help: String = ""
    var actions: [String] = []
    var attributes: [String] = []
    var enabled: Bool?
    var selected: Bool?
    var settableValue: Bool = false
    var childCount: Int = 0
    var path: [String] = []
}

func snapshot(_ el: AXUIElement, path: [String] = []) -> ElementSnapshot {
    var s = ElementSnapshot()
    s.role = axStr(el, kAXRoleAttribute) ?? ""
    s.subrole = axStr(el, kAXSubroleAttribute) ?? ""
    s.identifier = axStr(el, kAXIdentifierAttribute) ?? ""
    s.description = axStr(el, kAXDescriptionAttribute) ?? ""
    s.title = axStr(el, kAXTitleAttribute) ?? ""
    s.help = axStr(el, kAXHelpAttribute) ?? ""
    if let v = axAttr(el, kAXValueAttribute) as? String { s.valuePreview = v }
    s.actions = axActions(el)
    s.attributes = axAttrs(el)
    if let b = axAttr(el, kAXEnabledAttribute) as? NSNumber { s.enabled = b.boolValue }
    if s.attributes.contains("AXSelected") {
        s.selected = (axAttr(el, "AXSelected") as? NSNumber)?.boolValue
    }
    var settable: DarwinBoolean = false
    if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success {
        s.settableValue = settable.boolValue
    }
    s.childCount = axChildren(el).count
    s.path = path
    return s
}

func isInteractive(_ s: ElementSnapshot) -> Bool {
    if !s.actions.isEmpty { return true }
    switch s.role {
    case "AXButton", "AXMenuButton", "AXMenuItem", "AXTextField", "AXTextArea",
         "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
         "AXLink", "AXSlider", "AXTab", "AXSegmentedControl", "AXToggle":
        return true
    default:
        return s.settableValue
    }
}

func label(_ s: ElementSnapshot) -> String {
    for c in [s.description, s.title, s.valuePreview, s.identifier] where !c.isEmpty { return c }
    return ""
}

// MARK: - 遍历

func traverse(_ el: AXUIElement, depth: Int = 0, path: [String] = [],
              _ visit: (AXUIElement, Int, [String]) -> Bool) {
    if depth > cfg.maxDepth { return }
    if !visit(el, depth, path) { return }
    let s = snapshot(el, path: path)
    let next = path + ["\(s.role)\(s.identifier.isEmpty ? "" : "#" + s.identifier)"]
    for c in axChildren(el) { traverse(c, depth: depth + 1, path: next, visit) }
}

// MARK: - 输出

func jsonEscape(_ s: String) -> String {
    var out = ""
    for ch in s.unicodeScalars {
        switch ch {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if ch.value < 0x20 { out += String(format: "\\u%04x", ch.value) }
            else { out.unicodeScalars.append(ch) }
        }
    }
    return out
}

func jsonString(_ s: String) -> String { "\"\(jsonEscape(s))\"" }

func snapshotJSON(_ s: ElementSnapshot) -> String {
    var parts: [String] = []
    parts.append("\"role\":\(jsonString(s.role))")
    if !s.subrole.isEmpty { parts.append("\"subrole\":\(jsonString(s.subrole))") }
    if !s.identifier.isEmpty { parts.append("\"identifier\":\(jsonString(s.identifier))") }
    if !s.description.isEmpty { parts.append("\"description\":\(jsonString(s.description))") }
    if !s.title.isEmpty { parts.append("\"title\":\(jsonString(s.title))") }
    if !s.help.isEmpty { parts.append("\"help\":\(jsonString(s.help))") }
    if !s.valuePreview.isEmpty { parts.append("\"value\":\(jsonString(String(s.valuePreview.prefix(200))))") }
    parts.append("\"actions\":[\(s.actions.map { jsonString($0) }.joined(separator: ","))]")
    parts.append("\"attributes\":[\(s.attributes.map { jsonString($0) }.joined(separator: ","))]")
    if let e = s.enabled { parts.append("\"enabled\":\(e)") }
    if let sel = s.selected { parts.append("\"selected\":\(sel)") }
    parts.append("\"valueSettable\":\(s.settableValue)")
    parts.append("\"childCount\":\(s.childCount)")
    return "{" + parts.joined(separator: ",") + "}"
}

func printTree(_ el: AXUIElement, depth: Int = 0, path: [String] = []) {
    let s = snapshot(el, path: path)
    let ind = String(repeating: "  ", count: depth)
    var line = "\(ind)\(s.role)"
    if !s.subrole.isEmpty { line += "/\(s.subrole)" }
    if !s.identifier.isEmpty { line += " #\(s.identifier)" }
    if !s.description.isEmpty { line += " D=[\(s.description.prefix(70))]" }
    if !s.title.isEmpty { line += " T=[\(s.title.prefix(50))]" }
    if !s.valuePreview.isEmpty { line += " V=[\(s.valuePreview.replacingOccurrences(of: "\n", with: "⏎").prefix(50))]" }
    if let e = s.enabled, !e { line += " (disabled)" }
    if let sel = s.selected, sel { line += " (selected)" }
    if !s.actions.isEmpty { line += " acts=\(s.actions)" }
    print(line)
    if depth >= cfg.maxDepth { return }
    let next = path + ["\(s.role)\(s.identifier.isEmpty ? "" : "#" + s.identifier)"]
    for c in axChildren(el) { printTree(c, depth: depth + 1, path: next) }
}

// MARK: - 子命令

func cmdState(_ app: NSRunningApplication, _ appEl: AXUIElement) {
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
    let win = axAttr(appEl, kAXFocusedWindowAttribute) as! AXUIElement?
    print("app:            \(app.localizedName ?? "?") (pid \(app.processIdentifier))")
    print("bundle:         \(app.bundleIdentifier ?? "?")")
    print("version:        \(app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String } ?? "?")")
    print("frontmost:      \(front)")
    print("geminiActive:   \(front == app.localizedName)")
    print("AXWindows:      \((axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement])?.count ?? -1)")
    print("AXChildren:     \(axChildren(appEl).count)")
    print("focusedWindow:  \(win.flatMap { axStr($0, kAXTitleAttribute) } ?? "nil")")
    print("axTrusted:      \(AXIsProcessTrusted())")
}

func cmdTree(_ appEl: AXUIElement) {
    for r in roots(appEl) { printTree(r) }
}

func cmdControls(_ appEl: AXUIElement, asJSON: Bool) {
    var found: [ElementSnapshot] = []
    var seen = Set<String>()
    for r in roots(appEl) {
        traverse(r) { el, depth, path in
            let s = snapshot(el, path: path)
            guard isInteractive(s) else { return true }
            // 去重：同 role+identifier+description 只保留第一次（AX 树有大量重复包装层）
            let key = "\(s.role)|\(s.identifier)|\(s.description)|\(s.title)"
            if seen.contains(key) { return true }
            seen.insert(key)
            var ss = s
            ss.path = path
            found.append(ss)
            return true
        }
    }
    if asJSON {
        let body = found.map { snapshotJSON($0) }.joined(separator: ",\n  ")
        print("{\"total\":\(found.count),\"controls\":[\n  \(body)\n]}")
    } else {
        print("共 \(found.count) 个可交互控件\n")
        for s in found {
            var line = "\(s.role)"
            if !s.subrole.isEmpty { line += "/\(s.subrole)" }
            if !s.identifier.isEmpty { line += " #\(s.identifier)" }
            let l = label(s)
            if !l.isEmpty { line += " [\(l.prefix(70))]" }
            if s.settableValue { line += " (valueSettable)" }
            if let e = s.enabled, !e { line += " (disabled)" }
            if let sel = s.selected { line += sel ? " (selected)" : " (unselected)" }
            if !s.actions.isEmpty { line += " → \(s.actions.joined(separator: ","))" }
            print(line)
        }
    }
}

func cmdDump(_ appEl: AXUIElement, selector: String) {
    var target: AXUIElement?
    for r in roots(appEl) {
        traverse(r) { el, _, _ in
            if target != nil { return false }
            let s = snapshot(el)
            var hit = false
            if selector.hasPrefix("#") { hit = s.identifier == String(selector.dropFirst()) }
            else if selector.hasPrefix("desc=") { hit = s.description == String(selector.dropFirst(5)) }
            else if selector.hasPrefix("role=") { hit = s.role == String(selector.dropFirst(5)) }
            else { hit = s.identifier == selector || s.description == selector || label(s) == selector }
            if hit { target = el; return false }
            return true
        }
    }
    guard let t = target else { print("not found: \(selector)"); exit(2) }
    let s = snapshot(t)
    print("role:           \(s.role)")
    print("subrole:        \(s.subrole)")
    print("identifier:     \(s.identifier)")
    print("description:    \(s.description)")
    print("title:          \(s.title)")
    print("help:           \(s.help)")
    print("value:          \(s.valuePreview.prefix(300))")
    print("enabled:        \(s.enabled.map(String.init) ?? "-")")
    print("selected:       \(s.selected.map(String.init) ?? "-")")
    print("valueSettable:  \(s.settableValue)")
    print("actions:        \(s.actions)")
    print("attributes:     \(s.attributes)")
    print("children:       \(s.childCount)")
}

func cmdPopover(_ appEl: AXUIElement, selector: String) {
    var target: AXUIElement?
    for r in roots(appEl) {
        traverse(r) { el, _, _ in
            if target != nil { return false }
            let s = snapshot(el)
            if selector.hasPrefix("#") {
                if s.identifier == String(selector.dropFirst()) { target = el; return false }
            } else if s.description == selector || label(s) == selector {
                target = el; return false
            }
            return true
        }
    }
    guard let t = target else { print("not found: \(selector)"); exit(2) }
    print("pressing: \(snapshot(t).identifier) [\(snapshot(t).description)]")
    let err = AXUIElementPerformAction(t, kAXPressAction as CFString)
    print("press result: \(err.rawValue)")
    usleep(1_800_000)

    // 找新出现的 popover/menu
    var pops: [AXUIElement] = []
    for r in roots(appEl) {
        traverse(r) { el, _, _ in
            let role = axStr(el, kAXRoleAttribute) ?? ""
            if role == "AXPopover" || role == "AXMenu" || role == "AXSheet" { pops.append(el) }
            return true
        }
    }
    print("popovers found: \(pops.count)")
    for (i, p) in pops.enumerated() {
        print("--- popover \(i) ---")
        printTree(p)
    }
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
guard let sub = args.first else {
    print("usage: axprobe <state|tree|controls|dump|popover> [args] [--depth N] [--json]")
    exit(1)
}

if let di = args.firstIndex(of: "--depth"), di + 1 < args.count, let d = Int(args[di + 1]) { cfg.maxDepth = d }
let asJSON = args.contains("--json")

guard let (app, appEl) = geminiApp() else {
    print("Gemini is not running (bundle id: \(cfg.bundleID))")
    exit(1)
}

switch sub {
case "state": cmdState(app, appEl)
case "tree": cmdTree(appEl)
case "controls": cmdControls(appEl, asJSON: asJSON)
case "dump":
    guard args.count > 1 else { print("usage: axprobe dump <#id|desc=...|role=...>"); exit(1) }
    cmdDump(appEl, selector: args[1])
case "popover":
    guard args.count > 1 else { print("usage: axprobe popover <#id|description>"); exit(1) }
    cmdPopover(appEl, selector: args[1])
default:
    print("unknown subcommand: \(sub)")
    exit(1)
}
