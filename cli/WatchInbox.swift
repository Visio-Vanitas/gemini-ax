// WatchInbox.swift — 完成通知、异步完成监听（Watch）与本地持久化收件箱（Inbox）
//
// 职责：
// - send --notify <agent> 或 ask 超时后登记 ~/.config/gemini-ax/pending_notifications.json（watches.lock 互斥）。
// - server 后台每 2.5s 调用 runWatchTick 巡检（无待监听项时零 AX 调用），连续 2 次空闲防抖确认完成。
// - 若用户切走会话（conv_id 变化），仅标记 switchedAway 绝不强行切回打断用户。
// - 投递前先原子落盘 ~/.config/gemini-ax/notifications/<watch_id>.json，再通过 bridge bus 唤醒目标 agent，
//   支持离线留存、指数退避重试与 (agent|conv_id|reply_cursor) 幂等去重。

import Foundation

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

