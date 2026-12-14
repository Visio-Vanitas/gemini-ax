# gemini-ax

macOS 上 Google Gemini 桌面客户端（`com.google.GeminiMacOS`）的 Accessibility（AX）探查工具与控件参考。

## 为什么存在

Gemini 桌面端没有 AppleScript 字典、没有本地 HTTP 端口、没有可用的 deep link 参数注入。
唯一可行的程序化控制通道是 **macOS Accessibility API**。

本项目提供：
1. `probe/axprobe` —— 独立 Swift CLI，可导出完整 AX 树、所有可交互控件、单个元素全属性、菜单弹窗内容。
2. `docs/CONTROLS.md` —— 人工整理的控件参考，含每个控件的 role / identifier / description / 动作 / 可写性。
3. `docs/controls.json` —— 机器可读的完整控件快照。

## 核心结论（先读这个）

- **全程可以不抢焦点**：`AXUIElementSetAttributeValue` 和 `AXPerformAction` 都不会改变前台应用。
- **必须设 `AXUIElementSetMessagingTimeout`**：否则大树上会静默丢子树（实测 68 个会话变 0 个）。
- **`AXEnabled` 在 `AXTextArea` 上不可信**：要用 `AXUIElementIsAttributeSettable(AXValue)` 判断可写性。
- **转录区是虚拟化的**：只能读到视口内节点，不是完整历史。
- **模型对自身权限的自我报告不可信**：见 `docs/CONTROLS.md` §5.3。

## 快速开始

```bash
cd probe
swiftc -O axprobe.swift -o axprobe

./axprobe state                              # 环境摘要
./axprobe controls                           # 所有可交互控件
./axprobe tree --depth 6                     # AX 树
./axprobe dump "#send_button"                # 单元素全属性
./axprobe popover "#tab_stop_model_selector" # 展开菜单看选项
```

需要终端在「系统设置 → 隐私与安全性 → 辅助功能」中被授权。

## 关键控件速查

| 用途 | 定位方式 |
|---|---|
| 输入框 | `AXTextArea`，description ∈ {`Ask Gemini`, `What's next?`, `Assign a task`} |
| 发送 | `AXButton#send_button`（输入非空时出现，需等 enabled） |
| 停止/判定生成中 | `AXButton#stop_button` 是否存在 |
| 切换会话 | `AXButton#sidebar.conversation.c_<hash>` |
| Chat/Task 模式 | `AXButton#chat-input-mode-ask` / `#chat-input-mode-assign`（看哪个有 `AXSelected`） |
| 模型 | `AXButton#tab_stop_model_selector` → popover |
| 思考强度 | 模型 popover 内的 `Thinking level` → 二级 popover |

## 目录结构

```
gemini-ax/
├── docs/
│   ├── CONTROLS.md      # 控件参考（主要文档）
│   └── controls.json    # 机器可读快照
└── probe/
    └── axprobe.swift    # 探查器源码
```

## 版本

针对 Gemini 1.153.4.1690 / macOS 27.2.0 实测。
UI 改版后请重新运行 `./axprobe controls` 并更新 `docs/CONTROLS.md`。
