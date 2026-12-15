// Tools.swift — MCP 工具 Schema 定义（默认 Codex 风格 3 工具门面 + 可选全量/兼容视图）
//
// 视图模式：
// - simple（默认）：仅暴露 `gemini` 与 `gemini-reply` 两个工具，极大降低 schema token 开销。
// - full：暴露 3 个门面工具 + 11 个底层 gemini_* AX 原语 + 4 个可选 bridge_* 工具。
// - legacy：暴露 v0.2.x 的 11 个 gemini_* + 4 个可选 bridge_* 工具。

import Foundation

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

