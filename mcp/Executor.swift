// Executor.swift — MCP tools/call 参数校验、CLI/Socket 调度与结果组装
//
// 关键约束：
// - 无论 tools/list 处于何种视图，tools/call 始终向后兼容全部工具。
// - `gemini` / `gemini-reply` 同步返回 Codex 惯例字段（threadId/conversationId/content）与 structuredContent。
// - `bridge_*` 工具强制传 --direct 绕过 server.sock（无需 AX 权限与锁）。

import Foundation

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

