// main.swift — gemini-ax-mcp JSON-RPC 2.0 请求路由与主事件循环

import Foundation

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
                "version": "0.4.0"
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
