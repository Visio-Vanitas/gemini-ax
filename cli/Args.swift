// Args.swift — CLI 参数结构定义、命令行解析与帮助文档（usage）

import Foundation

// MARK: - 参数解析

struct Args {
    var sub = ""
    var conv: String?
    var text: String?
    var textFile: String?
    var model: String?
    var thinking: String?
    var mode: String?
    var limit: Int = 0
    var newChat = false
    var currentConv = false   // 显式允许发送到当前会话（避免误发到用户正在用的会话）
    var wait = false
    var timeout: Double = 300
    var submitFlag = true
    var json = false
    var yes = false
    var every: String?        // 定时器周期，如 30m / 2h / 1d / 60s
    var id: String?           // 定时任务 id
    var once: Bool = false    // 一次性定时（配合 --at 或 --in）
    var at: String?           // 绝对时间 HH:MM 或 ISO8601
    var dryRun = false
    var notify: String?       // 通过 bridge bus 通知的 agent 名
    var notifyMac = false     // 发送 macOS 通知
    var interval: Int = 60
    var md = false
    var withThinking = false
    var expandThinking = false // 显式展开折叠思考按钮并读取后还原
    var detail: String?       // minimal | normal | full
    var since: String?        // 增量读取游标（上次 read/ask 返回的 cursor）
    var maxChars: Int = 0     // 字符预算上限（超限截断保留尾部）
    var query: String?        // list 标题/id 关键字过滤
    var instance: Int?        // 多开实例索引（0-based，按 PID 升序）
    var pid: Int32?           // 直接指定 Gemini.app PID
    var spawn = false         // instances --spawn 启动新实例
    var direct = false        // 跳过 server.sock 代理，直接在当前进程执行 AX
    var sockPath: String?     // 自定义 server.sock 路径
    var allowUntrusted = false // 仅调试用：允许在无 AX 权限时启动 server
    // 网桥/文件桥可选增强参数
    var bridgeEnabledOverride: Bool? = nil // --bridge / --no-bridge
    var queue: String?        // --queue <dir|default>
    var cmd: String?          // --cmd <shell cmd>
    var cwd: String?          // --cwd <dir>
    var url: String?          // --url <http url>
    var method: String?       // --method GET|POST|...
    var body: String?         // --body <str>
    var outFile: String?      // --out <path>
    var host: String?         // --host <ssh host>
    var toAgent: String?      // --to <agent>
    var fromAgent: String?    // --from <name>
    var agentName: String?    // --agent <name>
    var actionName: String?   // --action <bridge action>
    var paramsJSON: String?   // --params <json object>
    var ttlSec: Double?       // --ttl <sec>
    var noClaim = false       // --no-claim
    // watch / inbox 参数
    var convIDArg: String?    // --conv-id <sidebar.conversation.c_...>
    var ackID: String?        // --ack <watch_id>
    var unackedOnly = false   // --unacked
    var positionalRest: [String] = []

    /// 从原始参数里取 --key 的整数值
    func intArg(_ key: String) -> Int? {
        let raw = Array(CommandLine.arguments.dropFirst())
        if let i = raw.firstIndex(of: key), i + 1 < raw.count { return Int(raw[i+1]) }
        return nil
    }
}

func parseArgs() -> Args {
    var a = Args()
    let raw = Array(CommandLine.arguments.dropFirst())
    var i = 0
    var positional: [String] = []
    while i < raw.count {
        let x = raw[i]
        func val() -> String {
            i += 1
            return i < raw.count ? raw[i] : ""
        }
        switch x {
        case "--conv": a.conv = val()
        case "--text": a.text = val()
        case "--file": a.textFile = val()
        case "--model": a.model = val()
        case "--thinking": a.thinking = val()
        case "--mode": a.mode = val()
        case "--limit": a.limit = Int(val()) ?? 0
        case "--timeout": a.timeout = Double(val()) ?? 300
        case "--new": a.newChat = true
        case "--current": a.currentConv = true
        case "--wait": a.wait = true
        case "--no-submit": a.submitFlag = false
        case "-y", "--yes": a.yes = true
        case "--every": a.every = val()
        case "--id": a.id = val()
        case "--once": a.once = true
        case "--at": a.at = val()
        case "--dry-run": a.dryRun = true
        case "--notify": a.notify = val()
        case "--notify-mac": a.notifyMac = true
        case "--interval": a.interval = Int(val()) ?? 60
        case "--md": a.md = true
        case "--with-thinking": a.withThinking = true
        case "--expand-thinking": a.expandThinking = true
        case "--detail": a.detail = val().lowercased()
        case "--since": a.since = val()
        case "--max-chars": a.maxChars = Int(val()) ?? 0
        case "--query": a.query = val()
        case "--instance": a.instance = Int(val())
        case "--pid": a.pid = Int32(val())
        case "--spawn": a.spawn = true
        case "--direct": a.direct = true
        case "--sock": a.sockPath = val()
        case "--allow-untrusted": a.allowUntrusted = true
        case "--no-bridge": a.bridgeEnabledOverride = false
        case "--bridge": a.bridgeEnabledOverride = true
        case "--queue": a.queue = val()
        case "--cmd": a.cmd = val()
        case "--cwd": a.cwd = val()
        case "--url": a.url = val()
        case "--method": a.method = val()
        case "--body": a.body = val()
        case "--out": a.outFile = val()
        case "--host": a.host = val()
        case "--to": a.toAgent = val()
        case "--from": a.fromAgent = val()
        case "--agent": a.agentName = val()
        case "--action": a.actionName = val()
        case "--params": a.paramsJSON = val()
        case "--ttl": a.ttlSec = Double(val())
        case "--no-claim": a.noClaim = true
        case "--conv-id": a.convIDArg = val()
        case "--ack": a.ackID = val()
        case "--unacked": a.unackedOnly = true
        case "--json": a.json = true
        case "-h", "--help": usage()
        case "--version", "-V": a.sub = "version"
        default:
            if x.hasPrefix("-") { fail(action: "args", error: "unknown flag \(x)") }
            positional.append(x)
        }
        i += 1
    }
    if a.pid == nil, let envPid = ProcessInfo.processInfo.environment["GEMINI_AX_PID"], let p = Int32(envPid) {
        a.pid = p
    }
    if a.instance == nil, let envInst = ProcessInfo.processInfo.environment["GEMINI_AX_INSTANCE"], let idx = Int(envInst) {
        a.instance = idx
    }
    if let first = positional.first, a.sub.isEmpty {
        a.sub = first
        positional.removeFirst()
    }
    a.positionalRest = positional
    if a.text == nil, let p = positional.first { a.text = p }
    return a
}

func usage() -> Never {
    print("""
    gemini-ax — 无焦点驱动 Gemini 桌面客户端

    USAGE
      gemini-ax server start|stop|status|restart    管理后台可信 Unix socket 服务器
      gemini-ax instances [--spawn]                 列出所有 Gemini 实例（或启动新实例）
      gemini-ax list [--query Q] [--limit N]        列出/过滤侧栏会话
      gemini-ax recommend --query <提示词|关键词> [--limit N]  推荐相关会话
      gemini-ax state                               当前状态（模式/模型/思考强度/是否生成中）
      gemini-ax switch --conv <标题|id>             切换会话
      gemini-ax read [--conv X] [--limit N] [--since C] [--detail minimal|normal|full] [--max-chars N]
      gemini-ax delete --conv <标题|id> [-y]        删除会话（-y 跳过二次确认；已知不生效，见 README）

    ASYNC WAKEUP
      gemini-ax send --text "..." --notify <agent>  发送后不等待，完成时自动唤醒该 agent
      gemini-ax watch [list|add|tick|cancel]        查看/管理后台完成监听
      gemini-ax inbox [--agent X] [--unacked] [--ack ID]  读取已投递的完成通知

    BRIDGE（可选增强，默认开启）
      gemini-ax bridge status|exec|http|ssh|bus|raw|gc
      gemini-ax --no-bridge ...                     本次禁用网桥增强
      gemini-ax config bridge on|off                持久化开关（~/.config/gemini-ax/config.json）

    TIMERS
      gemini-ax schedule --text "..." --every 30m [--conv X] [--mode task] [--instance N]
      gemini-ax schedule --text "..." --once --at 09:30
      gemini-ax schedule                            列出所有定时任务
      gemini-ax unschedule --id <id>                删除定时任务
      gemini-ax tick [--dry-run]                    执行到期任务
      gemini-ax send --text <内容> [选项]           注入并发送
      gemini-ax ask  --text <内容> [选项]           发送 + 等待完成 + 返回回复
      gemini-ax new-chat [--mode task|chat]         新建会话
      gemini-ax mode task|chat                      切换 Chat/Task 模式
      gemini-ax model <关键词>                      选择模型 (auto/hydrogen/neon/carbon)
      gemini-ax thinking <low|medium|high>          设置思考强度

    全局/输出选项
      --instance <N>       指定多开实例索引（0-based，按 PID 升序；亦支持 GEMINI_AX_INSTANCE）
      --pid <PID>          直接指定 Gemini.app 进程 PID（亦支持 GEMINI_AX_PID）
      --detail <级别>      minimal（仅最后一条助手正文）| normal（无 thinking）| full（含 thinking）
      --since <cursor>     增量读取：只返回该游标之后新增的 turns
      --max-chars <N>      字符上限（超限保留尾部并标记 truncated:true）
      --query <关键词>     list 按标题或 id 子串过滤

    SEND/ASK 选项
      --conv <标题|id>     目标会话（与 --new / --current 三选一，必须显式指定）
      --current            显式发送到当前活跃会话
      --text <内容>        要发送的文本
      --file <路径>        从文件读取内容（与 --text 二选一）
      --mode task|chat     先切到指定模式
      --model <关键词>     先选模型
      --thinking <级别>    先设思考强度
      --new                先新建会话
      --no-submit          只注入不发送
      --wait               发送后等待生成完成（ask 默认开启）
      --timeout <秒>       等待上限，默认 300
      --notify <agent>     完成后唤醒该 agent（send 为异步监听，ask 为完成时通知）
      --notify-mac         完成后发 macOS 本地通知

    MENTION
      在 --text 中直接写 @连接器名 即可触发 MCP 连接器，例如：
        gemini-ax ask --text "@Gemini Net Bridge 执行 ls ~/Projects"

    NOTES
      全程不抢焦点。转录区是虚拟化的，read 只返回视口内节点。
    """)
    exit(0)
}

func fail(action: String, error: String, code: String? = nil) -> Never {
    var o = Out(); o.action = action; o.code = code; o.error = error
    o.emit()
}

