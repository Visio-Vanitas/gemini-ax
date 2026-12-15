// Server.swift — 后台受信任 Unix Socket 代理服务（gemini-ax server）
//
// 职责：
// - 监听 ~/.config/gemini-ax/server.sock（权限 0600），为无 TCC 权限的 Electron MCP 宿主/沙箱进程代理 AX 调用。
// - 按 read/write 与目标 PID 分桶建立串行队列，通过受信任 --direct worker 子进程隔离每次 AX 调用。
// - 内置后台 watcherQueue（2.5s 周期）驱动异步完成通知（WatchInbox）。

import Cocoa
import ApplicationServices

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

