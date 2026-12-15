// main.swift — gemini-ax CLI 顶层入口与子命令分发路由
//
// 执行顺序：
// 1. 解析命令行参数，优先分发无需单实例 AX 锁的命令（watch/inbox/config/bridge/server/instances/schedule 等）。
// 2. 未指定 --direct 时优先走 ~/.config/gemini-ax/server.sock 代理（可信终端下自动拉起 server）。
// 3. 绑定目标 Gemini.app 实例（app / axApp）并分发具体 AX 子命令。

import Cocoa
import ApplicationServices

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
