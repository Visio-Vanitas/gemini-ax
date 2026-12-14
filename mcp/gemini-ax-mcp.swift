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

// MARK: - Tool Definitions

let kViewportCaveat = "Transcript is virtualized; only AXStaticText nodes currently rendered in the visible viewport are returned, not the full conversation history."
let kSidebarCaveat = "Lists conversations currently exposed in the Gemini.app sidebar AX tree."

func toolDefinitions() -> [[String: Any]] {
    let modeSchema: [String: Any] = [
        "type": "string",
        "enum": ["task", "chat"],
        "description": "Session mode: 'task' (agentic workspace mode) or 'chat' (standard conversation). Only switchable on a new/empty chat while not generating."
    ]
    let modelSchema: [String: Any] = [
        "type": "string",
        "enum": ["auto", "hydrogen", "neon", "carbon"],
        "description": "Model selector key exposed by Gemini.app."
    ]
    let thinkingSchema: [String: Any] = [
        "type": "string",
        "enum": ["low", "medium", "high"],
        "description": "Thinking/reasoning effort level. Only available when the active model exposes the Thinking control."
    ]

    return [
        [
            "name": "gemini_state",
            "description": "Query the current Gemini.app UI state (active conversation, mode, model, thinking level, and whether a response is currently generating). Runs in the background without stealing window focus.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_list",
            "description": "List conversations currently exposed in the Gemini.app sidebar, returning each item's id (c_...) and title.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_switch",
            "description": "Switch the active conversation in Gemini.app by sidebar conversation id (e.g. 'c_...') or title. Runs in the background without stealing focus.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "conv": [
                        "type": "string",
                        "description": "Target conversation id (c_...) or title match."
                    ]
                ],
                "required": ["conv"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_read",
            "description": "Read visible text nodes from the current (or specified) conversation. IMPORTANT: The transcript view is virtualized, so this returns only text nodes currently rendered in the viewport (partial: true), not necessarily the full conversation history.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "conv": [
                        "type": "string",
                        "description": "Optional conversation id or title to switch to before reading."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "description": "Optional maximum number of trailing visible text nodes to return."
                    ]
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_send",
            "description": "Send a prompt to Gemini.app WITHOUT waiting for the reply (fire-and-forget). Use gemini_ask instead if you need the model's response. Supports @ConnectorName mentions as plain text inside 'text'. Do not pass both 'conv' and 'new_chat: true'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Prompt text to enter into the Gemini composer."
                    ],
                    "conv": [
                        "type": "string",
                        "description": "Optional existing conversation id or title to switch to before sending."
                    ],
                    "new_chat": [
                        "type": "boolean",
                        "description": "If true, open a new blank conversation before sending. Mutually exclusive with 'conv'."
                    ],
                    "mode": modeSchema,
                    "model": modelSchema,
                    "thinking": thinkingSchema,
                    "no_submit": [
                        "type": "boolean",
                        "description": "If true, populate the composer input without clicking Send (dry-run / draft check)."
                    ]
                ],
                "required": ["text"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_ask",
            "description": "Send a prompt to Gemini.app and WAIT until generation finishes (stop_button disappears) or timeout_sec expires, then return visible viewport text nodes. Use this for synchronous request/reply; use gemini_send for fire-and-forget. Note: returned messages reflect the visible viewport (partial: true). On timeout, returns isError: true along with any partial text captured so far.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Prompt text to send to Gemini."
                    ],
                    "conv": [
                        "type": "string",
                        "description": "Optional existing conversation id or title to reuse. Mutually exclusive with 'new_chat: true'."
                    ],
                    "new_chat": [
                        "type": "boolean",
                        "description": "If true, start a new blank conversation before asking. Mutually exclusive with 'conv'."
                    ],
                    "mode": modeSchema,
                    "model": modelSchema,
                    "thinking": thinkingSchema,
                    "timeout_sec": [
                        "type": "integer",
                        "minimum": 5,
                        "maximum": 1800,
                        "default": 300,
                        "description": "Maximum seconds to wait for Gemini to finish generating (default 300). If exceeded, returns an error containing any partial visible output."
                    ]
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
                    "mode": modeSchema
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_mode",
            "description": "Switch the current blank conversation between 'task' and 'chat' mode. Fails if Gemini is currently generating or if the active conversation is not a new/empty chat.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mode": modeSchema
                ],
                "required": ["mode"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_model",
            "description": "Select the active model in Gemini.app ('auto', 'hydrogen', 'neon', or 'carbon'). On failure, returns the list of models currently exposed by the UI.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "model": modelSchema
                ],
                "required": ["model"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "gemini_set_thinking",
            "description": "Set the thinking/reasoning effort level ('low', 'medium', or 'high'). Fails explicitly if the current model does not expose a Thinking selector.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "level": thinkingSchema
                ],
                "required": ["level"],
                "additionalProperties": false
            ]
        ]
    ]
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

func makeToolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
    return [
        "content": [
            [
                "type": "text",
                "text": jsonString(payload)
            ]
        ],
        "isError": isError
    ]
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
    let resolved = resolveCLIBinary()
    guard let cliBin = resolved.path else {
        return makeToolResult([
            "ok": false,
            "error": "gemini-ax CLI binary not found. Set GEMINI_AX_BIN or run 'make install'.",
            "searched_paths": resolved.searched
        ], isError: true)
    }

    var cliArgs: [String] = []
    var timeoutSec: Double = 45.0
    var tempFileURL: URL?
    defer {
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    let validModes = Set(["task", "chat"])
    let validModels = Set(["auto", "hydrogen", "neon", "carbon"])
    let validThinking = Set(["low", "medium", "high"])

    switch name {
    case "gemini_state":
        cliArgs = ["state"]

    case "gemini_list":
        cliArgs = ["list"]

    case "gemini_switch":
        guard let conv = stringArg(arguments, "conv") else {
            return makeToolResult(["ok": false, "error": "Missing required parameter 'conv'."], isError: true)
        }
        cliArgs = ["switch", "--conv", conv]

    case "gemini_read":
        cliArgs = ["read"]
        if let conv = stringArg(arguments, "conv") {
            cliArgs += ["--conv", conv]
        }
        if let limit = intArg(arguments, "limit") {
            if limit < 1 {
                return makeToolResult(["ok": false, "error": "Parameter 'limit' must be >= 1."], isError: true)
            }
            cliArgs += ["--limit", String(limit)]
        }

    case "gemini_send", "gemini_ask":
        let isAsk = (name == "gemini_ask")
        guard let text = arguments["text"] as? String, !text.isEmpty else {
            return makeToolResult(["ok": false, "error": "Missing required non-empty parameter 'text'."], isError: true)
        }
        let conv = stringArg(arguments, "conv")
        let newChat = boolArg(arguments, "new_chat")
        if conv != nil && newChat {
            return makeToolResult(["ok": false, "error": "Parameters 'conv' and 'new_chat: true' are mutually exclusive."], isError: true)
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

    case "gemini_new_chat":
        cliArgs = ["new-chat"]
        if let mode = stringArg(arguments, "mode") {
            guard validModes.contains(mode) else {
                return makeToolResult(["ok": false, "error": "Invalid 'mode': \(mode). Expected 'task' or 'chat'."], isError: true)
            }
            cliArgs += ["--mode", mode]
        }

    case "gemini_set_mode":
        guard let mode = stringArg(arguments, "mode"), validModes.contains(mode) else {
            return makeToolResult(["ok": false, "error": "Parameter 'mode' is required and must be 'task' or 'chat'."], isError: true)
        }
        cliArgs = ["mode", mode]

    case "gemini_set_model":
        guard let model = stringArg(arguments, "model"), validModels.contains(model) else {
            return makeToolResult(["ok": false, "error": "Parameter 'model' is required and must be auto|hydrogen|neon|carbon."], isError: true)
        }
        cliArgs = ["model", model]

    case "gemini_set_thinking":
        guard let level = stringArg(arguments, "level"), validThinking.contains(level) else {
            return makeToolResult(["ok": false, "error": "Parameter 'level' is required and must be low|medium|high."], isError: true)
        }
        cliArgs = ["thinking", level]

    default:
        return makeToolResult(["ok": false, "error": "Unknown tool: \(name)"], isError: true)
    }

    let run = runCLI(binary: cliBin, args: cliArgs, timeoutSec: timeoutSec)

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

    // Honestly surface known AX limitations in structured output
    if name == "gemini_read" || name == "gemini_ask" {
        if let messages = parsed["messages"] as? [Any] {
            parsed["partial"] = true
            parsed["visible_node_count"] = messages.count
            parsed["caveat"] = kViewportCaveat
        }
    } else if name == "gemini_list" {
        if let conversations = parsed["conversations"] as? [Any] {
            parsed["count"] = conversations.count
            parsed["caveat"] = kSidebarCaveat
        }
    }

    let okFlag = (parsed["ok"] as? Bool) ?? (run.exitCode == 0)
    let isError = !okFlag || run.exitCode != 0
    if isError && parsed["exit_code"] == nil && run.exitCode != 0 {
        parsed["exit_code"] = run.exitCode
    }
    return makeToolResult(parsed, isError: isError)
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
                "version": "0.1.0"
            ],
            "instructions": "Controls the native macOS Gemini.app in the background via the gemini-ax CLI (macOS Accessibility API) without stealing window focus. Use gemini_ask to send and wait for a reply, or gemini_send for fire-and-forget. Note that gemini_read and gemini_ask only return text nodes currently rendered in the virtualized viewport (partial: true), not full conversation history."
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

let reader = StdioReader()
while let frame = reader.nextFrame() {
    guard let obj = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] else {
        writeFrame(makeErrorResponse(id: NSNull(), code: -32700, message: "Parse error"), mode: frame.mode)
        continue
    }
    handleRequest(obj, mode: frame.mode)
}
