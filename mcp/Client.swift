// Client.swift — gemini-ax CLI 发现、子进程执行、Unix Socket 直连客户端与特性开关
//
// 职责：
// - 优先直连 ~/.config/gemini-ax/server.sock，使无 TCC 权限的 MCP 宿主免授权可用。
// - 解析桥接开关（GEMINI_AX_BRIDGE / config.json）与工具集视图（GEMINI_AX_MCP_TOOLS=simple|full|legacy）。

import Foundation

// MARK: - CLI Discovery & Subprocess Execution

struct CLIRunResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

func resolveCLIBinary() -> (path: String?, searched: [String]) {
    let fm = FileManager.default
    var candidates: [String] = []

    if let envBin = ProcessInfo.processInfo.environment["GEMINI_AX_BIN"], !envBin.isEmpty {
        candidates.append((envBin as NSString).expandingTildeInPath)
    }

    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
    let selfDir = selfPath.deletingLastPathComponent()
    candidates.append(selfDir.appendingPathComponent("gemini-ax").path)
    candidates.append(selfDir.deletingLastPathComponent().appendingPathComponent("cli/gemini-ax").path)
    candidates.append((NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/gemini-ax"))

    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for dir in pathEnv.split(separator: ":") {
            let p = (String(dir) as NSString).appendingPathComponent("gemini-ax")
            if !candidates.contains(p) {
                candidates.append(p)
            }
        }
    }

    for path in candidates {
        if fm.isExecutableFile(atPath: path) {
            return (path, candidates)
        }
    }
    return (nil, candidates)
}

func runCLI(binary: String, args: [String], timeoutSec: Double) -> CLIRunResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binary)
    proc.arguments = args

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    proc.standardInput = FileHandle.nullDevice

    var outData = Data()
    var errData = Data()
    let ioGroup = DispatchGroup()

    do {
        try proc.run()
    } catch {
        return CLIRunResult(
            exitCode: -1,
            stdout: "",
            stderr: "Failed to launch \(binary): \(error.localizedDescription)",
            timedOut: false
        )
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
    proc.terminationHandler = { _ in
        exitSem.signal()
    }

    var timedOut = false
    if exitSem.wait(timeout: .now() + timeoutSec) == .timedOut {
        timedOut = true
        proc.terminate()
        if exitSem.wait(timeout: .now() + 2.0) == .timedOut {
            kill(proc.processIdentifier, SIGKILL)
            _ = exitSem.wait(timeout: .now() + 1.0)
        }
    }

    _ = ioGroup.wait(timeout: .now() + 2.0)

    let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
    let stderrStr = String(data: errData, encoding: .utf8) ?? ""
    return CLIRunResult(
        exitCode: proc.terminationStatus,
        stdout: stdoutStr,
        stderr: stderrStr,
        timedOut: timedOut
    )
}

func writeTempPromptFile(_ text: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("gemini-ax-mcp-\(UUID().uuidString).txt")
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

// MARK: - Unix Socket Client (gemini-ax server)

func defaultServerSockPath() -> String {
    if let env = ProcessInfo.processInfo.environment["GEMINI_AX_SOCK"], !env.isEmpty {
        return (env as NSString).expandingTildeInPath
    }
    return (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/server.sock")
}

func callServerSocket(args: [String], timeoutSec: Double) -> CLIRunResult? {
    let sockPath = defaultServerSockPath()
    guard FileManager.default.fileExists(atPath: sockPath) else { return nil }
    signal(SIGPIPE, SIG_IGN)

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(sockPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count < maxLen else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (i, b) in pathBytes.enumerated() {
            rawBuf[i] = b
        }
    }
    let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)
    addr.sun_len = UInt8(addrLen)

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: Int(max(5.0, ceil(timeoutSec + 5.0))), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let connRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, addrLen)
        }
    }
    guard connRes == 0 else { return nil }

    let payload: [String: Any] = [
        "op": "exec",
        "args": args,
        "timeout_sec": timeoutSec
    ]
    guard var reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return nil }
    reqData.append(0x0A)

    let wroteAll = reqData.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return true }
        var sent = 0
        while sent < reqData.count {
            let n = Darwin.write(fd, base.advanced(by: sent), reqData.count - sent)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }
    guard wroteAll else { return nil }

    var respData = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while respData.count < 16 * 1024 * 1024 {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        if let nl = buf[0..<n].firstIndex(of: 0x0A) {
            respData.append(contentsOf: buf[0..<nl])
            break
        }
        respData.append(contentsOf: buf[0..<n])
    }
    guard !respData.isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
        return nil
    }

    let exitCode = Int32((obj["exit_code"] as? Int) ?? ((obj["ok"] as? Bool) == true ? 0 : 1))
    let stdoutStr = obj["stdout"] as? String ?? ""
    let stderrStr = obj["stderr"] as? String ?? ""
    let timedOut = (obj["timed_out"] as? Bool) ?? false
    return CLIRunResult(exitCode: exitCode, stdout: stdoutStr, stderr: stderrStr, timedOut: timedOut)
}

// MARK: - Optional Bridge Feature Toggle

func isBridgeEnabled() -> Bool {
    // Precedence: CLI flags > GEMINI_AX_BRIDGE env > ~/.config/gemini-ax/config.json > default (true)
    let argv = CommandLine.arguments
    if argv.contains("--no-bridge") { return false }
    if argv.contains("--bridge") { return true }

    if let env = ProcessInfo.processInfo.environment["GEMINI_AX_BRIDGE"]?
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
        if ["0", "false", "off", "no"].contains(env) { return false }
        if ["1", "true", "on", "yes"].contains(env) { return true }
    }

    let cfgPath = (NSHomeDirectory() as NSString).appendingPathComponent(".config/gemini-ax/config.json")
    if let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let bridge = obj["bridge"] as? [String: Any],
       let enabled = bridge["enabled"] as? Bool {
        return enabled
    }
    return true
}

/// Controls which tools are advertised in `tools/list` (all tools remain callable in `tools/call` for backward compatibility).
/// Modes: "simple" (default, Codex-style 3-tool surface: gemini + gemini-reply + gemini-recommend), "full" (all AX + optional bridge), "legacy" (v0.2.x gemini_* + bridge_*).
func mcpToolsetMode() -> String {
    let argv = CommandLine.arguments
    if argv.contains("--full-tools") { return "full" }
    if argv.contains("--legacy-tools") { return "legacy" }
    if argv.contains("--simple-tools") { return "simple" }
    for (idx, a) in argv.enumerated() {
        if a.hasPrefix("--tools=") {
            let v = String(a.dropFirst("--tools=".count)).lowercased()
            if ["simple", "full", "legacy"].contains(v) { return v }
        } else if a == "--tools", idx + 1 < argv.count {
            let v = argv[idx + 1].lowercased()
            if ["simple", "full", "legacy"].contains(v) { return v }
        }
    }
    if let env = ProcessInfo.processInfo.environment["GEMINI_AX_MCP_TOOLS"]?
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       ["simple", "full", "legacy"].contains(env) {
        return env
    }
    return "simple"
}

