// Schedule.swift — 定时任务管理与只 fork 不碰 AX 的调度守护进程
//
// 关键约束：
// - AX RPC 在 Gemini.app 主线程串行处理，常驻调度进程若直接调用 AX 会导致并发阻塞。
// - 因此 daemon 只负责看表，到点后 fork 一次性 `gemini-ax ask` 子进程执行并回收。
// - launchd 进程无 macOS TCC 辅助功能权限（AXIsProcessTrusted() == false），需在用户会话启动。

import Foundation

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

