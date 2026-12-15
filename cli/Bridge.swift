// Bridge.swift — 可选文件队列网桥客户端（gemini-net-bridge 协议融合）
//
// 职责：
// - 管理 ~/.config/gemini-ax/config.json（默认开启，支持 --no-bridge / GEMINI_AX_BRIDGE=0 关闭）。
// - 零依赖原生文件队列提交：心跳快速失败 → 原子写 inbox/.<id>.json.tmp 并 rename → 轮询 outbox/<id>.result.json。
// - 超时自动清理未消费请求，提供 bridge gc 清理过期 outbox/processed 堆积。
// - 所有超时循环统一使用 CFAbsoluteTimeGetCurrent()，避免 macOS dyld 下 Foundation.Date.>= 符号兼容问题。

import Foundation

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

