import Foundation

// MARK: - Framing & Stdio Transport

enum FramingMode {
    case newline
    case contentLength
}

struct IncomingFrame {
    let payload: Data
    let mode: FramingMode
}

final class StdioReader {
    private var buffer = Data()
    private var eof = false

    private func readMore() -> Bool {
        if eof { return false }
        var chunk = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
        if n <= 0 {
            eof = true
            return false
        }
        buffer.append(contentsOf: chunk[0..<n])
        return true
    }

    private func trimLeadingWhitespace() {
        while let first = buffer.first,
              first == 0x20 || first == 0x09 || first == 0x0D || first == 0x0A {
            buffer.removeFirst()
        }
    }

    func nextFrame() -> IncomingFrame? {
        while true {
            trimLeadingWhitespace()
            if buffer.isEmpty {
                if !readMore() { return nil }
                continue
            }

            let first = buffer[buffer.startIndex]

            // Case 1: Newline-delimited JSON
            if first == 0x7B || first == 0x5B { // '{' or '['
                if let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                    buffer.removeSubrange(buffer.startIndex...nlIdx)
                    let trimmed = lineData.last == 0x0D ? lineData.dropLast() : lineData
                    if trimmed.isEmpty { continue }
                    return IncomingFrame(payload: Data(trimmed), mode: .newline)
                }
                if !readMore() {
                    let remaining = buffer
                    buffer.removeAll()
                    return remaining.isEmpty ? nil : IncomingFrame(payload: remaining, mode: .newline)
                }
                continue
            }

            // Case 2: LSP-style Content-Length framing
            let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let lflf = Data([0x0A, 0x0A])
            let sepRange = buffer.range(of: crlfcrlf) ?? buffer.range(of: lflf)

            guard let headerEnd = sepRange else {
                if !readMore() {
                    // Fallback: treat remaining buffer as a single line
                    let remaining = buffer
                    buffer.removeAll()
                    return remaining.isEmpty ? nil : IncomingFrame(payload: remaining, mode: .newline)
                }
                continue
            }

            let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
            let headerText = String(data: headerData, encoding: .utf8) ?? ""
            var contentLength: Int?
            for line in headerText.components(separatedBy: .newlines) {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2,
                   parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                   let len = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                   len >= 0 {
                    contentLength = len
                }
            }

            buffer.removeSubrange(buffer.startIndex..<headerEnd.upperBound)

            guard let length = contentLength else {
                continue
            }

            while buffer.count < length {
                if !readMore() { return nil }
            }

            let body = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + length))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + length))
            return IncomingFrame(payload: body, mode: .contentLength)
        }
    }
}

func writeFrame(_ object: [String: Any], mode: FramingMode) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        return
    }
    var out = Data()
    switch mode {
    case .newline:
        out.append(data)
        out.append(0x0A)
    case .contentLength:
        let header = "Content-Length: \(data.count)\r\n\r\n"
        out.append(Data(header.utf8))
        out.append(data)
    }
    out.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var written = 0
        while written < out.count {
            let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), out.count - written)
            if n <= 0 { break }
            written += n
        }
    }
}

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
/// Modes: "simple" (default, Codex-style 2-tool surface: gemini + gemini-reply), "full" (all AX + optional bridge), "legacy" (v0.2.x gemini_* + bridge_*).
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

// MARK: - Tool Definitions

func toolDefinitions() -> [[String: Any]] {
    let modeSchema: [String: Any] = [
        "type": "string",
        "enum": ["task", "chat"],
        "description": "Session mode: 'task' (agentic workspace) or 'chat'. Only switchable on a new/empty chat while not generating."
    ]
    let modelSchema: [String: Any] = [
        "type": "string",
        "enum": ["auto", "hydrogen", "neon", "carbon"],
        "description": "Model selector key exposed by Gemini.app."
    ]
    let thinkingSchema: [String: Any] = [
        "type": "string",
        "enum": ["low", "medium", "high"],
        "description": "Thinking effort level. Only available when the active model exposes the Thinking control."
    ]
    let detailSchema: [String: Any] = [
        "type": "string",
        "enum": ["minimal", "normal", "full"],
        "default": "minimal",
        "description": "Output verbosity: 'minimal' (default, last/new assistant text only — lowest tokens), 'normal' (visible turns without thinking), 'full' (turns + thinking steps)."
    ]
    let maxCharsSchema: [String: Any] = [
        "type": "integer",
        "minimum": 0,
        "default": 8000,
        "description": "Max character budget (keeps newest tail; 0 = unlimited, default 8000). Sets truncated:true when exceeded."
    ]
    let instanceSchema: [String: Any] = [
        "type": "integer",
        "minimum": 0,
        "description": "Optional 0-based Gemini.app instance index (sorted by PID; see gemini_instances)."
    ]
    let pidSchema: [String: Any] = [
        "type": "integer",
        "minimum": 1,
        "description": "Optional target Gemini.app process PID."
    ]
    let notifySchema: [String: Any] = [
        "type": "string",
        "description": "Optional agent name (e.g. 'claude', 'codex') to wake up via bridge bus + local inbox when generation finishes. Returns watch_id on async send or timeout."
    ]
    let notifyMacSchema: [String: Any] = [
        "type": "boolean",
        "description": "If true, also send a macOS local notification when generation finishes."
    ]

    let simpleTools: [[String: Any]] = [
        [
            "name": "gemini",
            "description": "Send a prompt to Gemini.app in the background without stealing focus and wait for the reply. A conversation target is REQUIRED: pass conversationId/threadId to reuse an existing conversation, or new_chat:true to start a new one (or current:true to explicitly target the active conversation). Returns threadId, conversationId, and content. Use gemini-recommend to find the right conversationId first. Pass async:true for fire-and-forget (optionally with notify).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": [
                        "type": "string",
                        "description": "The prompt to send to Gemini."
                    ],
                    "conversationId": [
                        "type": "string",
                        "description": "Existing conversation ID (sidebar.conversation.c_... or c_...) or exact title to reuse. Required unless new_chat:true or current:true."
                    ],
                    "threadId": [
                        "type": "string",
                        "description": "Alias for conversationId."
                    ],
                    "new_chat": [
                        "type": "boolean",
                        "description": "If true, start a new conversation. Mutually exclusive with conversationId/threadId and current."
                    ],
                    "current": [
                        "type": "boolean",
                        "description": "If true, explicitly send to the currently active conversation (use only when the user asked to continue it)."
                    ],
                    "model": modelSchema,
                    "mode": modeSchema,
                    "thinking": thinkingSchema,
                    "timeout_sec": [
                        "type": "integer",
                        "minimum": 5,
                        "maximum": 1800,
                        "default": 300,
                        "description": "Max seconds to wait for completion (default 300)."
                    ],
                    "async": [
                        "type": "boolean",
                        "default": false,
                        "description": "If true, send without waiting (fire-and-forget) and return threadId + cursor (+ watch_id if notify is set)."
                    ],
                    "notify": notifySchema,
                    "notify_mac": notifyMacSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["prompt"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini-reply",
            "description": "Continue an existing Gemini.app conversation by threadId (or conversationId) returned from a prior 'gemini' call. Runs in the background without stealing focus.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": [
                        "type": "string",
                        "description": "The follow-up prompt to send to Gemini."
                    ],
                    "threadId": [
                        "type": "string",
                        "description": "The threadId (conv_id, e.g. sidebar.conversation.c_...) returned by 'gemini'."
                    ],
                    "conversationId": [
                        "type": "string",
                        "description": "Alias for threadId."
                    ],
                    "timeout_sec": [
                        "type": "integer",
                        "minimum": 5,
                        "maximum": 1800,
                        "default": 300,
                        "description": "Max seconds to wait for completion (default 300)."
                    ],
                    "async": [
                        "type": "boolean",
                        "default": false,
                        "description": "If true, send without waiting (fire-and-forget) and return threadId + cursor (+ watch_id if notify is set)."
                    ],
                    "notify": notifySchema,
                    "notify_mac": notifyMacSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["prompt", "threadId"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini-recommend",
            "description": "Recommend existing Gemini.app conversations for a prompt/query (title token overlap + recency). Call this before 'gemini' when unsure which conversation to reuse; then pass the chosen conversationId to 'gemini' or use 'gemini-reply'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "The task/prompt text or a few keywords describing the topic."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 20,
                        "default": 5,
                        "description": "Max recommendations to return (default 5)."
                    ],
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["query"],
                "additionalProperties": false
            ]
        ]
    ]

    let toolsetMode = mcpToolsetMode()
    if toolsetMode == "simple" {
        return simpleTools
    }

    var tools: [[String: Any]] = (toolsetMode == "full") ? simpleTools : []
    tools.append(contentsOf: [
        [
            "name": "gemini_instances",
            "description": "List all running Gemini.app instances (index, pid, active, title), or spawn a new isolated instance (spawn: true) without stealing focus. Each instance has independent active conversation and per-PID locks.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "spawn": [
                        "type": "boolean",
                        "description": "If true, launch a new independent Gemini.app instance in the background."
                    ]
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_state",
            "description": "Query the current Gemini.app UI state (pid, active conversation, mode, model, thinking level, generating). Runs in the background without stealing focus.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_list",
            "description": "List or search conversations in the Gemini.app sidebar. Defaults to limit=20 to save tokens; pass query to filter by title/id or limit=0 for all.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Optional case-insensitive substring filter on conversation title or id."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 0,
                        "default": 20,
                        "description": "Max conversations to return (default 20; 0 = all)."
                    ],
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_switch",
            "description": "Switch the active conversation in Gemini.app by sidebar conversation id or title. Runs in the background without stealing focus.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "conv": [
                        "type": "string",
                        "description": "Target conversation id (c_...) or title match."
                    ],
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["conv"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_read",
            "description": "Read visible transcript from the current (or specified) conversation. Defaults to detail='minimal' (last assistant reply only) and max_chars=8000 for token efficiency. Pass 'since' (cursor from prior read/ask/send) to fetch only new turns. With detail='full', collapsed thinking blocks report thinking_collapsed:true without clicking UI; pass expand_thinking:true to temporarily expand collapsed thinking sections, read them, and restore collapsed state. Transcript is virtualized (partial: true).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "conv": [
                        "type": "string",
                        "description": "Optional conversation id or title to switch to before reading."
                    ],
                    "detail": detailSchema,
                    "expand_thinking": [
                        "type": "boolean",
                        "description": "If true, temporarily AXPress collapsed thinking toggles (up to 6 in scope) to read thinking steps, then restore collapsed state. Acquires session lock; auto-selects detail='full' when detail is omitted."
                    ],
                    "since": [
                        "type": "string",
                        "description": "Optional cursor from a prior read/ask/send to return only newer turns."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "description": "Optional maximum number of trailing turns to return."
                    ],
                    "max_chars": maxCharsSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_send",
            "description": "Send a prompt to Gemini.app WITHOUT waiting for the reply (fire-and-forget). Returns a 'cursor' you can later pass to gemini_read(since=cursor). Use gemini_ask if you need the reply synchronously. Supports @ConnectorName mentions as plain text. A conversation target is REQUIRED: 'conv' (existing id/exact title), 'new_chat: true', or 'current: true'. Do not pass both 'conv' and 'new_chat: true'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Prompt text to enter into the Gemini composer."
                    ],
                    "conv": [
                        "type": "string",
                        "description": "Existing conversation id or exact title to switch to before sending. Required unless new_chat or current is true."
                    ],
                    "new_chat": [
                        "type": "boolean",
                        "description": "If true, open a new blank conversation before sending. Mutually exclusive with 'conv'."
                    ],
                    "current": [
                        "type": "boolean",
                        "description": "If true, explicitly send to the currently active conversation."
                    ],
                    "mode": modeSchema,
                    "model": modelSchema,
                    "thinking": thinkingSchema,
                    "no_submit": [
                        "type": "boolean",
                        "description": "If true, populate the composer input without clicking Send."
                    ],
                    "notify": [
                        "type": "string",
                        "description": "Optional agent name (e.g. 'claude', 'codex') to wake up via bridge bus + local inbox once Gemini finishes generating. Returns a watch_id."
                    ],
                    "notify_mac": [
                        "type": "boolean",
                        "description": "If true, also send a macOS local notification when generation finishes."
                    ],
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["text"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_ask",
            "description": "Send a prompt to Gemini.app and WAIT until generation finishes or timeout_sec expires, then return the new assistant reply and a 'cursor'. Defaults to detail='minimal' and max_chars=8000 (no duplicate messages array). A conversation target is REQUIRED: 'conv' (existing id/exact title), 'new_chat: true', or 'current: true'. On timeout, returns isError: true with any partial text captured.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Prompt text to send to Gemini."
                    ],
                    "conv": [
                        "type": "string",
                        "description": "Existing conversation id or exact title to reuse. Required unless new_chat or current is true. Mutually exclusive with 'new_chat: true'."
                    ],
                    "new_chat": [
                        "type": "boolean",
                        "description": "If true, start a new blank conversation before asking. Mutually exclusive with 'conv'."
                    ],
                    "current": [
                        "type": "boolean",
                        "description": "If true, explicitly send to the currently active conversation."
                    ],
                    "mode": modeSchema,
                    "model": modelSchema,
                    "thinking": thinkingSchema,
                    "detail": detailSchema,
                    "max_chars": maxCharsSchema,
                    "timeout_sec": [
                        "type": "integer",
                        "minimum": 5,
                        "maximum": 1800,
                        "default": 300,
                        "description": "Max seconds to wait for completion (default 300)."
                    ],
                    "notify": [
                        "type": "string",
                        "description": "Optional agent name to notify on completion (and automatically register an async watch if ask times out while still generating)."
                    ],
                    "notify_mac": [
                        "type": "boolean",
                        "description": "If true, also send a macOS local notification on completion."
                    ],
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["text"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_new_chat",
            "description": "Create and switch to a new blank conversation in Gemini.app, optionally selecting 'task' or 'chat' mode.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mode": modeSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_mode",
            "description": "Switch the current blank conversation between 'task' and 'chat' mode. Fails if generating or not on a blank chat.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mode": modeSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["mode"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_model",
            "description": "Select the active model in Gemini.app ('auto', 'hydrogen', 'neon', or 'carbon'). On failure, returns available models.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "model": modelSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["model"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_thinking",
            "description": "Set the thinking effort level ('low', 'medium', or 'high'). Fails explicitly if the current model has no Thinking selector.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "level": thinkingSchema,
                    "instance": instanceSchema,
                    "pid": pidSchema
                ],
                "required": ["level"],
                "additionalProperties": false
            ]
        ]
    ])

    if isBridgeEnabled() {
        let queueSchema: [String: Any] = [
            "type": "string",
            "description": "Optional file-queue directory path (defaults to configured queue_dir, e.g. /tmp/gemini_bridge)."
        ]
        tools.append(contentsOf: [
            [
                "name": "bridge_status",
                "description": "[Optional bridge enhancement] Check file-queue bridge status (enabled, daemon heartbeat liveness, queue inbox/outbox/processed counts).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "queue": queueSchema
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "bridge_exec",
                "description": "[Optional bridge enhancement] Run a non-interactive host command via the atomic file-queue bridge (local_exec). Works even from sandboxed clients without AX permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "command": [
                            "type": "string",
                            "description": "Shell command string to execute on the unsandboxed host."
                        ],
                        "cwd": [
                            "type": "string",
                            "description": "Optional working directory."
                        ],
                        "queue": queueSchema,
                        "timeout_sec": [
                            "type": "integer",
                            "minimum": 5,
                            "maximum": 600,
                            "default": 120,
                            "description": "Timeout in seconds (default 120)."
                        ]
                    ],
                    "required": ["command"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "bridge_bus",
                "description": "[Optional bridge enhancement] Peer-to-peer agent mailbox over the file-queue bridge (op: 'send' | 'recv' | 'reply') for coordinating across local agents.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "op": [
                            "type": "string",
                            "enum": ["send", "recv", "reply"],
                            "description": "Mailbox operation: 'send' a task, 'recv' pending messages, or 'reply' to a claimed message."
                        ],
                        "to": [
                            "type": "string",
                            "description": "Target agent name for op='send' (e.g. 'claude', 'codex')."
                        ],
                        "agent": [
                            "type": "string",
                            "description": "Agent mailbox name for op='recv'."
                        ],
                        "message_id": [
                            "type": "string",
                            "description": "Message ID for op='reply'."
                        ],
                        "text": [
                            "type": "string",
                            "description": "Prompt text (for 'send') or reply output (for 'reply')."
                        ],
                        "from": [
                            "type": "string",
                            "description": "Optional sender name (default 'gemini-ax')."
                        ],
                        "cwd": [
                            "type": "string",
                            "description": "Optional working directory hint for 'send'."
                        ],
                        "wait": [
                            "type": "boolean",
                            "description": "For 'send': if true, wait for peer reply up to timeout_sec."
                        ],
                        "limit": [
                            "type": "integer",
                            "minimum": 1,
                            "description": "For 'recv': max messages to return (default 10)."
                        ],
                        "no_claim": [
                            "type": "boolean",
                            "description": "For 'recv': peek without claiming."
                        ],
                        "queue": queueSchema,
                        "timeout_sec": [
                            "type": "integer",
                            "minimum": 5,
                            "maximum": 600,
                            "default": 120,
                            "description": "Timeout in seconds."
                        ]
                    ],
                    "required": ["op"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "bridge_raw",
                "description": "[Optional bridge enhancement] Submit any raw file-queue action (e.g. http_request, ssh_exec, git_clone, gh_cli, agent_list, agent_run) directly to the bridge daemon.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "description": "Bridge action name (e.g. 'http_request', 'ssh_exec', 'gh_cli', 'agent_list')."
                        ],
                        "params": [
                            "type": "object",
                            "description": "JSON object of action parameters."
                        ],
                        "queue": queueSchema,
                        "timeout_sec": [
                            "type": "integer",
                            "minimum": 5,
                            "maximum": 600,
                            "default": 120,
                            "description": "Timeout in seconds (default 120)."
                        ]
                    ],
                    "required": ["action"],
                    "additionalProperties": false
                ]
            ]
        ])
    }
    return tools
}

// MARK: - Tool Execution

func jsonString(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let s = String(data: data, encoding: .utf8) else {
        return "{\"ok\":false,\"error\":\"Failed to serialize tool output\"}"
    }
    return s
}

func makeToolResult(_ payload: [String: Any], isError: Bool, includeStructured: Bool = false) -> [String: Any] {
    var res: [String: Any] = [
        "content": [
            [
                "type": "text",
                "text": jsonString(payload)
            ]
        ],
        "isError": isError
    ]
    if includeStructured {
        res["structuredContent"] = payload
    }
    return res
}

func stringArg(_ args: [String: Any], _ key: String) -> String? {
    guard let v = args[key] as? String else { return nil }
    let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : v
}

func boolArg(_ args: [String: Any], _ key: String) -> Bool {
    if let b = args[key] as? Bool { return b }
    if let n = args[key] as? NSNumber { return n.boolValue }
    return false
}

func intArg(_ args: [String: Any], _ key: String) -> Int? {
    if let i = args[key] as? Int { return i }
    if let n = args[key] as? NSNumber { return n.intValue }
    return nil
}

func parseCLIJSON(_ stdout: String) -> [String: Any]? {
    let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let data = trimmed.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        return obj
    }
    // Fallback: try last non-empty line in case of stray output
    if let lastLine = trimmed.split(separator: "\n").last,
       let data = String(lastLine).data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        return obj
    }
    return nil
}

func executeTool(name: String, arguments: [String: Any]) -> [String: Any] {
    var cliArgs: [String] = []
    var timeoutSec: Double = 45.0
    var bypassServerSocket = false
    var tempFileURL: URL?
    defer {
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    let validModes = Set(["task", "chat"])
    let validModels = Set(["auto", "hydrogen", "neon", "carbon"])
    let validThinking = Set(["low", "medium", "high"])
    let validDetails = Set(["minimal", "normal", "full"])

    func appendInstanceArgs(_ dst: inout [String]) -> [String: Any]? {
        if let pid = intArg(arguments, "pid") {
            if pid < 1 {
                return makeToolResult(["ok": false, "error": "Parameter 'pid' must be >= 1."], isError: true)
            }
            dst += ["--pid", String(pid)]
        } else if let inst = intArg(arguments, "instance") {
            if inst < 0 {
                return makeToolResult(["ok": false, "error": "Parameter 'instance' must be >= 0."], isError: true)
            }
            dst += ["--instance", String(inst)]
        }
        return nil
    }

    let isCodexFacade = (name == "gemini" || name == "gemini-reply")

    switch name {
    case "gemini", "gemini-reply":
        let isReply = (name == "gemini-reply")
        guard let prompt = arguments["prompt"] as? String, !prompt.isEmpty else {
            return makeToolResult(["ok": false, "error": "Missing required non-empty parameter 'prompt'."], isError: true)
        }
        let convID = stringArg(arguments, "threadId") ?? stringArg(arguments, "conversationId")
        if isReply && convID == nil {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'threadId' (or 'conversationId')."], isError: true)
        }
        let newChat = boolArg(arguments, "new_chat")
        let useCurrent = boolArg(arguments, "current")
        if newChat && convID != nil {
            return makeToolResult(["ok": false, "error": "Parameters 'new_chat: true' and 'conversationId'/'threadId' are mutually exclusive."], isError: true)
        }
        if !isReply && convID == nil && !newChat && !useCurrent {
            // 必须明确会话目标：防止 agent 反复新建或误发到用户当前会话
            return makeToolResult([
                "ok": false,
                "code": "target_required",
                "error": "Conversation target required: pass 'conversationId'/'threadId' to reuse an existing conversation, or 'new_chat: true' to start a new one (or 'current: true' to explicitly target the active conversation). Call gemini_recommend or gemini_list (GEMINI_AX_MCP_TOOLS=full) to find the right conversationId."
            ], isError: true)
        }
        let isAsync = boolArg(arguments, "async")

        do {
            let url = try writeTempPromptFile(prompt)
            tempFileURL = url
            cliArgs = [isAsync ? "send" : "ask", "--file", url.path]
        } catch {
            return makeToolResult(["ok": false, "error": "Failed to stage prompt text: \(error.localizedDescription)"], isError: true)
        }

        if let cid = convID {
            cliArgs += ["--conv", cid]
        } else if newChat {
            cliArgs.append("--new")
        } else if useCurrent {
            cliArgs.append("--current")
        }
        if !isReply {
            if let mode = stringArg(arguments, "mode") {
                guard validModes.contains(mode) else {
                    return makeToolResult(["ok": false, "error": "Invalid 'mode': \(mode). Expected 'task' or 'chat'."], isError: true)
                }
                cliArgs += ["--mode", mode]
            }
            if let model = stringArg(arguments, "model") {
                guard validModels.contains(model) else {
                    return makeToolResult(["ok": false, "error": "Invalid 'model': \(model). Expected auto|hydrogen|neon|carbon."], isError: true)
                }
                cliArgs += ["--model", model]
            }
            if let thinking = stringArg(arguments, "thinking") {
                guard validThinking.contains(thinking) else {
                    return makeToolResult(["ok": false, "error": "Invalid 'thinking': \(thinking). Expected low|medium|high."], isError: true)
                }
                cliArgs += ["--thinking", thinking]
            }
        }
        if !isAsync {
            cliArgs += ["--detail", "minimal", "--max-chars", "8000"]
            let askTimeout = intArg(arguments, "timeout_sec") ?? 300
            if askTimeout < 5 || askTimeout > 1800 {
                return makeToolResult(["ok": false, "error": "Parameter 'timeout_sec' must be between 5 and 1800."], isError: true)
            }
            cliArgs += ["--timeout", String(askTimeout)]
            timeoutSec = Double(askTimeout) + 30.0
        } else {
            timeoutSec = 60.0
        }
        if let notifyAgent = stringArg(arguments, "notify") {
            cliArgs += ["--notify", notifyAgent]
        }
        if boolArg(arguments, "notify_mac") {
            cliArgs.append("--notify-mac")
        }
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini-recommend":
        guard let query = stringArg(arguments, "query") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'query'."], isError: true)
        }
        cliArgs = ["recommend", "--query", query]
        let recLimit = intArg(arguments, "limit") ?? 5
        if recLimit < 1 || recLimit > 20 {
            return makeToolResult(["ok": false, "error": "Parameter 'limit' must be between 1 and 20."], isError: true)
        }
        cliArgs += ["--limit", String(recLimit)]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_instances":
        cliArgs = ["instances"]
        if boolArg(arguments, "spawn") {
            cliArgs.append("--spawn")
        }

    case "gemini_state":
        cliArgs = ["state"]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_list":
        cliArgs = ["list"]
        if let q = stringArg(arguments, "query") {
            cliArgs += ["--query", q]
        }
        let listLimit = intArg(arguments, "limit") ?? 20
        if listLimit < 0 {
            return makeToolResult(["ok": false, "error": "Parameter 'limit' must be >= 0."], isError: true)
        }
        if listLimit > 0 {
            cliArgs += ["--limit", String(listLimit)]
        }
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_switch":
        guard let conv = stringArg(arguments, "conv") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'conv'."], isError: true)
        }
        cliArgs = ["switch", "--conv", conv]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_read":
        cliArgs = ["read"]
        if let conv = stringArg(arguments, "conv") {
            cliArgs += ["--conv", conv]
        }
        let expandThinking = boolArg(arguments, "expand_thinking")
        let detail = stringArg(arguments, "detail") ?? (expandThinking ? "full" : "minimal")
        guard validDetails.contains(detail) else {
            return makeToolResult(["ok": false, "error": "Invalid 'detail': \(detail). Expected minimal|normal|full."], isError: true)
        }
        cliArgs += ["--detail", detail]
        if expandThinking {
            cliArgs.append("--expand-thinking")
        }
        if let since = stringArg(arguments, "since") {
            cliArgs += ["--since", since]
        }
        if let limit = intArg(arguments, "limit") {
            if limit < 1 {
                return makeToolResult(["ok": false, "error": "Parameter 'limit' must be >= 1."], isError: true)
            }
            cliArgs += ["--limit", String(limit)]
        }
        let maxChars = intArg(arguments, "max_chars") ?? 8000
        if maxChars < 0 {
            return makeToolResult(["ok": false, "error": "Parameter 'max_chars' must be >= 0."], isError: true)
        }
        if maxChars > 0 {
            cliArgs += ["--max-chars", String(maxChars)]
        }
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_send", "gemini_ask":
        let isAsk = (name == "gemini_ask")
        guard let text = arguments["text"] as? String, !text.isEmpty else {
            return makeToolResult(["ok": false, "error": "Missing required non-empty parameter 'text'."], isError: true)
        }
        let conv = stringArg(arguments, "conv")
        let newChat = boolArg(arguments, "new_chat")
        let useCurrent = boolArg(arguments, "current")
        if conv != nil && newChat {
            return makeToolResult(["ok": false, "error": "Parameters 'conv' and 'new_chat: true' are mutually exclusive."], isError: true)
        }
        if conv == nil && !newChat && !useCurrent {
            return makeToolResult([
                "ok": false,
                "code": "target_required",
                "error": "Conversation target required: pass 'conv' (id or exact title) to reuse an existing conversation, or 'new_chat: true' to start a new one (or 'current: true' to explicitly target the active conversation)."
            ], isError: true)
        }

        do {
            let url = try writeTempPromptFile(text)
            tempFileURL = url
            cliArgs = [isAsk ? "ask" : "send", "--file", url.path]
        } catch {
            return makeToolResult(["ok": false, "error": "Failed to stage prompt text: \(error.localizedDescription)"], isError: true)
        }

        if let conv = conv {
            cliArgs += ["--conv", conv]
        }
        if newChat {
            cliArgs.append("--new")
        }
        if useCurrent {
            cliArgs.append("--current")
        }
        if let mode = stringArg(arguments, "mode") {
            guard validModes.contains(mode) else {
                return makeToolResult(["ok": false, "error": "Invalid 'mode': \(mode). Expected 'task' or 'chat'."], isError: true)
            }
            cliArgs += ["--mode", mode]
        }
        if let model = stringArg(arguments, "model") {
            guard validModels.contains(model) else {
                return makeToolResult(["ok": false, "error": "Invalid 'model': \(model). Expected auto|hydrogen|neon|carbon."], isError: true)
            }
            cliArgs += ["--model", model]
        }
        if let thinking = stringArg(arguments, "thinking") {
            guard validThinking.contains(thinking) else {
                return makeToolResult(["ok": false, "error": "Invalid 'thinking': \(thinking). Expected low|medium|high."], isError: true)
            }
            cliArgs += ["--thinking", thinking]
        }

        if isAsk {
            let detail = stringArg(arguments, "detail") ?? "minimal"
            guard validDetails.contains(detail) else {
                return makeToolResult(["ok": false, "error": "Invalid 'detail': \(detail). Expected minimal|normal|full."], isError: true)
            }
            cliArgs += ["--detail", detail]
            let maxChars = intArg(arguments, "max_chars") ?? 8000
            if maxChars < 0 {
                return makeToolResult(["ok": false, "error": "Parameter 'max_chars' must be >= 0."], isError: true)
            }
            if maxChars > 0 {
                cliArgs += ["--max-chars", String(maxChars)]
            }
            let askTimeout = intArg(arguments, "timeout_sec") ?? 300
            if askTimeout < 5 || askTimeout > 1800 {
                return makeToolResult(["ok": false, "error": "Parameter 'timeout_sec' must be between 5 and 1800."], isError: true)
            }
            cliArgs += ["--timeout", String(askTimeout)]
            timeoutSec = Double(askTimeout) + 30.0
        } else {
            if boolArg(arguments, "no_submit") {
                cliArgs.append("--no-submit")
            }
            timeoutSec = 60.0
        }
        if let notifyAgent = stringArg(arguments, "notify") {
            cliArgs += ["--notify", notifyAgent]
        }
        if boolArg(arguments, "notify_mac") {
            cliArgs.append("--notify-mac")
        }
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_new_chat":
        cliArgs = ["new-chat"]
        if let mode = stringArg(arguments, "mode") {
            guard validModes.contains(mode) else {
                return makeToolResult(["ok": false, "error": "Invalid 'mode': \(mode). Expected 'task' or 'chat'."], isError: true)
            }
            cliArgs += ["--mode", mode]
        }
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_set_mode":
        guard let mode = stringArg(arguments, "mode"), validModes.contains(mode) else {
            return makeToolResult(["ok": false, "error": "Parameter 'mode' is required and must be 'task' or 'chat'."], isError: true)
        }
        cliArgs = ["mode", mode]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_set_model":
        guard let model = stringArg(arguments, "model"), validModels.contains(model) else {
            return makeToolResult(["ok": false, "error": "Parameter 'model' is required and must be auto|hydrogen|neon|carbon."], isError: true)
        }
        cliArgs = ["model", model]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "gemini_set_thinking":
        guard let level = stringArg(arguments, "level"), validThinking.contains(level) else {
            return makeToolResult(["ok": false, "error": "Parameter 'level' is required and must be low|medium|high."], isError: true)
        }
        cliArgs = ["thinking", level]
        if let err = appendInstanceArgs(&cliArgs) { return err }

    case "bridge_status":
        bypassServerSocket = true
        cliArgs = ["--direct", "bridge", "status"]
        if let q = stringArg(arguments, "queue") { cliArgs += ["--queue", q] }
        timeoutSec = 15.0

    case "bridge_exec":
        guard isBridgeEnabled() else {
            return makeToolResult(["ok": false, "code": "bridge_disabled", "error": "Bridge enhancement is disabled."], isError: true)
        }
        guard let cmd = stringArg(arguments, "command") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'command'."], isError: true)
        }
        bypassServerSocket = true
        cliArgs = ["--direct", "bridge", "exec", "--cmd", cmd]
        if let cwd = stringArg(arguments, "cwd") { cliArgs += ["--cwd", cwd] }
        if let q = stringArg(arguments, "queue") { cliArgs += ["--queue", q] }
        let t = intArg(arguments, "timeout_sec") ?? 120
        cliArgs += ["--timeout", String(t)]
        timeoutSec = Double(t) + 15.0

    case "bridge_bus":
        guard isBridgeEnabled() else {
            return makeToolResult(["ok": false, "code": "bridge_disabled", "error": "Bridge enhancement is disabled."], isError: true)
        }
        guard let op = stringArg(arguments, "op") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'op' (send|recv|reply)."], isError: true)
        }
        bypassServerSocket = true
        cliArgs = ["--direct", "bridge", "bus", op]
        if let to = stringArg(arguments, "to") { cliArgs += ["--to", to] }
        if let agent = stringArg(arguments, "agent") { cliArgs += ["--agent", agent] }
        if let mid = stringArg(arguments, "message_id") { cliArgs += ["--id", mid] }
        if let text = stringArg(arguments, "text") { cliArgs += ["--text", text] }
        if let from = stringArg(arguments, "from") { cliArgs += ["--from", from] }
        if let cwd = stringArg(arguments, "cwd") { cliArgs += ["--cwd", cwd] }
        if boolArg(arguments, "wait") { cliArgs.append("--wait") }
        if let limit = intArg(arguments, "limit") { cliArgs += ["--limit", String(limit)] }
        if boolArg(arguments, "no_claim") { cliArgs.append("--no-claim") }
        if let q = stringArg(arguments, "queue") { cliArgs += ["--queue", q] }
        let t = intArg(arguments, "timeout_sec") ?? 120
        cliArgs += ["--timeout", String(t)]
        timeoutSec = Double(t) + 15.0

    case "bridge_raw":
        guard isBridgeEnabled() else {
            return makeToolResult(["ok": false, "code": "bridge_disabled", "error": "Bridge enhancement is disabled."], isError: true)
        }
        guard let act = stringArg(arguments, "action") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'action'."], isError: true)
        }
        bypassServerSocket = true
        cliArgs = ["--direct", "bridge", "raw", "--action", act]
        if let paramsObj = arguments["params"] as? [String: Any],
           JSONSerialization.isValidJSONObject(paramsObj),
           let data = try? JSONSerialization.data(withJSONObject: paramsObj, options: []),
           let jsonStr = String(data: data, encoding: .utf8) {
            cliArgs += ["--params", jsonStr]
        }
        if let q = stringArg(arguments, "queue") { cliArgs += ["--queue", q] }
        let t = intArg(arguments, "timeout_sec") ?? 120
        cliArgs += ["--timeout", String(t)]
        timeoutSec = Double(t) + 15.0

    default:
        return makeToolResult(["ok": false, "error": "Unknown tool: \(name)"], isError: true)
    }

    let run: CLIRunResult
    if !bypassServerSocket, let sockResult = callServerSocket(args: cliArgs, timeoutSec: timeoutSec) {
        run = sockResult
    } else {
        let resolved = resolveCLIBinary()
        guard let cliBin = resolved.path else {
            return makeToolResult([
                "ok": false,
                "error": "gemini-ax server is not running and gemini-ax CLI binary was not found. Start the server ('gemini-ax server start') or set GEMINI_AX_BIN.",
                "searched_paths": resolved.searched
            ], isError: true)
        }
        run = runCLI(binary: cliBin, args: cliArgs, timeoutSec: timeoutSec)
    }

    if run.timedOut {
        var payload: [String: Any] = [
            "ok": false,
            "error": "gemini-ax subprocess exceeded wall-clock timeout (\(Int(timeoutSec))s) and was terminated."
        ]
        if let parsed = parseCLIJSON(run.stdout) {
            payload["partial_cli_output"] = parsed
        }
        return makeToolResult(payload, isError: true)
    }

    guard var parsed = parseCLIJSON(run.stdout) else {
        return makeToolResult([
            "ok": false,
            "error": "gemini-ax returned non-JSON output.",
            "exit_code": run.exitCode,
            "stdout": run.stdout,
            "stderr": run.stderr
        ], isError: true)
    }

    // Keep output compact: viewport/sidebar semantics live in initialize.instructions & schemas;
    // here we preserve only compact boolean/numeric markers (partial, cursor, cursor_lost, truncated, total, returned).
    if name == "gemini_read" || name == "gemini_ask" || isCodexFacade {
        if parsed["partial"] == nil {
            parsed["partial"] = true
        }
    }

    // Codex-aligned response aliases on `gemini` / `gemini-reply` (while preserving all native fields)
    if isCodexFacade {
        if let cid = parsed["conv_id"] as? String, !cid.isEmpty {
            parsed["threadId"] = cid
            parsed["conversationId"] = cid
        }
        if let txt = parsed["text"] as? String {
            parsed["content"] = txt
        }
    }

    let okFlag = (parsed["ok"] as? Bool) ?? (run.exitCode == 0)
    let isError = !okFlag || run.exitCode != 0
    if isError && parsed["exit_code"] == nil && run.exitCode != 0 {
        parsed["exit_code"] = run.exitCode
    }
    return makeToolResult(parsed, isError: isError, includeStructured: isCodexFacade)
}

// MARK: - JSON-RPC 2.0 Server Loop

func makeErrorResponse(id: Any, code: Int, message: String) -> [String: Any] {
    return [
        "jsonrpc": "2.0",
        "id": id,
        "error": [
            "code": code,
            "message": message
        ]
    ]
}

func makeResultResponse(id: Any, result: Any) -> [String: Any] {
    return [
        "jsonrpc": "2.0",
        "id": id,
        "result": result
    ]
}

func handleRequest(_ req: [String: Any], mode: FramingMode) {
    let method = req["method"] as? String ?? ""
    let hasID = req.keys.contains("id") && !(req["id"] is NSNull)
    let id = req["id"] ?? NSNull()

    // Notifications (no id) must not receive a response per JSON-RPC 2.0 / MCP
    if !hasID {
        return
    }

    let params = req["params"] as? [String: Any] ?? [:]

    switch method {
    case "initialize":
        let clientVersion = params["protocolVersion"] as? String
        let supportedVersions = Set(["2024-11-05", "2025-03-26", "2025-06-18"])
        let negotiatedVersion = (clientVersion != nil && supportedVersions.contains(clientVersion!))
            ? clientVersion!
            : "2024-11-05"

        let result: [String: Any] = [
            "protocolVersion": negotiatedVersion,
            "capabilities": [
                "tools": [
                    "listChanged": false
                ]
            ],
            "serverInfo": [
                "name": "gemini-ax-mcp",
                "version": "0.3.0"
            ],
            "instructions": "Controls native macOS Gemini.app in the background via gemini-ax without stealing focus. Default Codex-style surface: gemini-recommend(query) finds the right existing conversation; gemini({prompt, conversationId}) or gemini-reply({prompt, threadId}) sends to it. A conversation target is REQUIRED on every send (conversationId/threadId, or new_chat:true, or current:true) so prompts never land in the wrong conversation by accident. Returns {threadId, conversationId, content}. Pass async:true (optionally with notify:'<agent>') for fire-and-forget with automatic completion wake-up. Connects to the trusted background Unix socket server (~/.config/gemini-ax/server.sock) when running so untrusted MCP hosts work without TCC Accessibility permission; if you get server_not_running, run 'gemini-ax server start' in a trusted Terminal. Set GEMINI_AX_MCP_TOOLS=full (or pass --full-tools) to advertise all low-level gemini_* and optional bridge_* tools in tools/list (all remain callable directly for backward compatibility)."
        ]
        writeFrame(makeResultResponse(id: id, result: result), mode: mode)

    case "ping":
        writeFrame(makeResultResponse(id: id, result: [:] as [String: Any]), mode: mode)

    case "tools/list":
        writeFrame(makeResultResponse(id: id, result: ["tools": toolDefinitions()]), mode: mode)

    case "tools/call":
        guard let toolName = params["name"] as? String, !toolName.isEmpty else {
            writeFrame(makeErrorResponse(id: id, code: -32602, message: "Missing tool name"), mode: mode)
            return
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let result = executeTool(name: toolName, arguments: arguments)
        writeFrame(makeResultResponse(id: id, result: result), mode: mode)

    default:
        writeFrame(makeErrorResponse(id: id, code: -32601, message: "Method not found: \(method)"), mode: mode)
    }
}

signal(SIGPIPE, SIG_IGN)
let reader = StdioReader()
while let frame = reader.nextFrame() {
    guard let obj = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] else {
        writeFrame(makeErrorResponse(id: NSNull(), code: -32700, message: "Parse error"), mode: frame.mode)
        continue
    }
    handleRequest(obj, mode: frame.mode)
}
