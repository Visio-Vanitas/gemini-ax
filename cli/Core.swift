// Core.swift — 全局常量、双层文件锁（flock）与统一 JSON 输出模型
//
// 关键约束：
// 1. 锁顺序固定为 session.lock（外层，写/切会话全程持有）→ ax.lock（内层，单次 AX 操作短持）。
//    waitIdle 休眠期间必须释放 ax.lock，避免阻塞其它进程的只读 state/list。
// 2. 锁文件按目标 Gemini.app PID 隔离，支持多开实例并行操作。
// 3. 所有 CLI 退出统一通过 Out.emit() / emitJSONDict() 输出单行 JSON。

import Cocoa
import ApplicationServices

// MARK: - 常量

enum C {
    static let version = "0.4.0"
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

