<p align="center">
  <img src="assets/logo.svg" width="96" height="96" alt="Agy Skydive Logo" />
</p>

<h1 align="center">Agy Skydive</h1>

<p align="center">
  <strong>受 OpenAI Skydive 原理启发的 Antigravity (<code>agy</code>) 原生 macOS 实时控屏与免 Key 语音插件</strong><br/>
  常驻 <code>ScreenCaptureKit</code> 20 FPS 内存环缓冲 · 亚 40ms AXUI 语义增量 · 27× 极速批处理 · 透明教学覆盖层 · <code>Your Mouse Wins</code> 三重安全
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2012.3%2B-0EA5E9?style=flat-square&logo=apple&logoColor=white" alt="macOS 12.3+" />
  <img src="https://img.shields.io/badge/Swift-Native%20Daemon-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
  <img src="https://img.shields.io/badge/MCP-Zero%20Deps%20Node%20ESM-22C55E?style=flat-square&logo=node.js&logoColor=white" alt="Node ESM MCP" />
  <img src="https://img.shields.io/badge/Voice-Apple%20Speech%20(%E2%8C%A5Space)-8B5CF6?style=flat-square" alt="Apple Speech" />
  <img src="https://img.shields.io/badge/license-MIT-64748B?style=flat-square" alt="MIT License" />
</p>

---

## ✨ 界面预览

![Agy Skydive Showcase — Floating HUD Pill, Live Voice Captions & Glowing Teaching Overlay](assets/showcase.jpg)

> **图中展示内容（概念效果图）**：顶部毛玻璃悬浮控制条（`LIVE` 状态 / `🎤 ⌥␣` 语音按钮 / 红色 `Stop` 急停）、实时语音字幕条，以及点击穿透的透明教学标注覆盖层（高亮框、引导箭头、脉冲圆圈与发光 AI 光标）。

---

## ⚡ 为什么比传统截屏循环 CUA 快 17×–27×？

传统 Computer Use Agent 慢在“**冷截屏 → 传全屏 Retina 大图 → 单步往返 → 盲睡 2 秒**”。**Agy Skydive** 将整个链路重构为 **原生 Swift 常驻守护进程 + 零依赖 Node.js MCP Server**：

| 维度 | 传统截屏循环 CUA | Agy Skydive |
| :--- | :--- | :--- |
| **屏幕采集** | 每步冷启动 `screencapture` 落盘 ~4.5 MB PNG | **常驻 `ScreenCaptureKit` 20 FPS 内存环缓冲**（0ms 冷启动，按需 JPEG + SoM） |
| **状态感知** | 每步上传全屏高分图，Token 爆炸 + TTFT 悬崖 | **AXUI 语义增量图 (`delta`) + 16×16 瓦片变化掩码**（~0.5–1.5 KB 文本） |
| **操作节奏** | 1 动作 = 1 轮 LLM 往返（5 步 ≈ 27.5s） | **单次批处理管线 (`skydive_act`)**，Fastest 档达 300–850+ actions/min |
| **等待策略** | 写死 `sleep(1500..3000ms)` | **事件驱动 `wait_change`**：画面一旦稳定立即唤醒（典型 90–140ms） |
| **语音交互** | 无 / 需额外付费 API | **内置 macOS 原生 `Speech` 语音输入**（支持 `zh-CN` 端侧识别，免 API Key） |
| **人机安全** | 无反馈、难以即时抢回控制权 | **`Your Mouse Wins` 物理鼠标接管 + 双击 `Esc` 急停 + 高危确认门禁** |

![Agy Skydive Measured Latency Benchmark](assets/benchmark.svg)

---

## 🏗️ 系统架构

![Agy Skydive Architecture Diagram](assets/architecture.svg)

- **`native/Sources/FrameEngine.swift`** — 常驻 `ScreenCaptureKit` 20 FPS 采集与 `16×16` 瓦片亮度指纹，按需编码 JPEG、Set-of-Mark (`som=true`) 和 Apple Vision OCR (`zh-Hans` + `en-US`)。
- **`native/Sources/AccessibilityEngine.swift`** — 极速 `AXUIElement` 语义树扫描，分配稳定短 ID (`e1..eN`) 并计算 `added / changed / removed` 增量。
- **`native/Sources/ActionExecutor.swift`** — 单次多步批处理执行器（`click` / `drag` / `scroll` / `type`（中文/长文本自动剪贴板无损秒贴）/ `hotkey` / `focus_app` / `open_url` / `wait_change` / `assert_ui`）。
- **`native/Sources/VoiceEngine.swift`** — 免 API Key 原生 `AVAudioEngine` + `SFSpeechRecognizer` 中文语音引擎（全局 `⌥Space` 或悬浮条 `🎤` 按钮触发，实时流式字幕，停顿自动发送到 Antigravity）。
- **`native/Sources/OverlayHUD.swift`** — 全屏点击穿透透明悬浮层（`sharingType = .none`，不会被录屏捕获）：发光 AI 光标、点击波纹、顶部控制条、实时字幕条与 Teaching Mode 标注层。
- **`native/Sources/SafetyMonitor.swift`** — 全局 `CGEventTap` 实时监测物理键鼠，强制执行 **`Your Mouse Wins`**、**双击 `Esc` 急停锁** 与 **Destructive Action Gate** 高危门禁。
- **`server/mcp-server.mjs`** — 零依赖 Node.js ESM MCP Server，通过 `<1.5ms` Unix Domain Socket 与 Swift 守护进程通信并自动拉起 `AgySkydiveDaemon.app`。
- **`server/live-bridge.mjs`** — 可选的 Gemini Multimodal Live WebSocket 实时视频流桥接器（设置 `GEMINI_API_KEY` 后可用）。

---

## 🧰 MCP 工具一览（7 个工具）

| 工具名 | 预加载 | 说明 |
| :--- | :---: | :--- |
| `skydive_status` | ✅ | 查询权限、20 FPS 实时流、安全状态、语音状态与累计提速指标；支持 `resume`、`open_permissions`、`show_hud`/`hide_hud` |
| `skydive_observe` | ✅ | 观察桌面：`delta`（最快、零视觉 Token）/ `full_ui` / `vision`（可选 `som: true`）/ `crop`（局部放大）/ `ocr: true` |
| `skydive_act` | ✅ | 高速批处理执行多步桌面操作（`fastest` ~27× / `default` ~17× / `careful`），内建 `wait_change`、`assert_ui` 与高危门禁 |
| `skydive_annotate` | ✅ | Teaching / Guide 模式：在屏幕上绘制 `box`、`highlight`、`circle`、`arrow`、`label`、`spotlight` 引导标注 |
| `skydive_voice` | ✅ | 控制原生免 Key 语音输入（`start`/`stop`/`cancel`/`toggle`/`history`/`request_permissions`），支持调整语种与停顿自动发送时长 |
| `skydive_stream_config` | 按需 | 调节采集 FPS（5–30）、JPEG 分辨率/质量、鼠标接管阈值（px）与双击 Esc 时间窗 |
| `skydive_live_bridge` | 按需 | 启动/停止可选的 Gemini Multimodal Live 实时视频流 WebSocket 桥接器 |

---

## 🚀 快速安装与构建

### 环境要求
- macOS 12.3+（推荐 macOS 14+ / Apple Silicon）
- Xcode Command Line Tools（`swiftc`）
- Node.js 18+（建议 Node 22+）
- Antigravity Desktop / CLI

### 1. 克隆到 Antigravity 插件目录

```bash
git clone https://github.com/yanglichuan/agy-skydive.git ~/.gemini/config/plugins/agy-skydive
cd ~/.gemini/config/plugins/agy-skydive
```

### 2. 编译原生 Swift 守护进程

```bash
chmod +x native/build.sh server/*.mjs
./native/build.sh
```

编译产物位于 `bin/AgySkydiveDaemon.app`（`LSUIElement = true`，不占用 Dock 图标，自动 ad-hoc 签名）。

### 3. 授予 macOS 系统权限

首次使用时，在 **系统设置 → 隐私与安全性** 中为 `bin/AgySkydiveDaemon.app` 启用以下权限：
- **屏幕录制（录屏与系统录音）**：用于 `ScreenCaptureKit` 20 FPS 实时流、视觉定位与 `wait_change`
- **辅助功能**：用于读取 `AXUIElement`、键鼠批处理、全局 `⌥Space` 热键及自动提交语音指令
- **麦克风 & 语音识别**：首次点击悬浮条 `🎤 ⌥␣` 按钮时由系统自动弹窗授权

> 提示：`.gemini` 是隐藏目录。在系统设置文件选择框中按 **`⌘ + Shift + G`**，粘贴 `~/.gemini/config/plugins/agy-skydive/bin/AgySkydiveDaemon.app` 回车即可快速选中，或直接从访达拖入列表。

### 4. 运行端到端自检与基准测试

```bash
node server/benchmark.mjs
```

实测基准参考（Apple Silicon Mac，编译零警告）：
- 守护进程冷启动自动拉起：`~116 ms`
- 热态 `MCP → UnixSocket → Swift` 平均延迟：`1.3 ms`
- `skydive_observe(delta)`：`0.8 ms`（**444 bytes** 文本 vs 传统 ~4.5 MB Retina PNG）
- 透明悬浮教学标注渲染与清除：`0.7 ms`
- 5 步批处理执行：`345.6 ms`（**~868 actions/min**，端到端等效提速 **~27.4×**）

---

## 🎤 免 API Key 中文语音用法

1. 点击屏幕顶部悬浮条上的蓝色 **`🎤 ⌥␣`** 按钮，或在任意应用中按 **`Option + Space`**。
2. 按钮变红显示 **`● 聆听中`**，下方弹出毛玻璃实时中文字幕条。
3. 直接说出指令，停顿 **1.5s**（可调至 `0.6–4.0s`）自动定稿并直接发送到 Antigravity 控屏；按一次 `Esc` 可取消本次录音。

---

## 🛡️ 安全设计（不可绕过）

- **Your Mouse Wins**：AI 执行期间只要移动物理鼠标（默认 >14px）、点击或敲击键盘，`<2ms` 内立即中断并交还控制权。
- **双击 `Esc` 急停锁**：`900ms` 内连按两次 `Esc` 立即冻结所有自动化动作，必须经用户明确确认后才调用 `skydive_status(action="resume")` 恢复。
- **高危操作门禁（Destructive Action Gate）**：匹配删除、清空废纸篓、永久删除、支付转账、`rm -rf` 等高风险操作时自动暂停，等待人工确认后才放行。

---

## 📄 目录结构

```text
agy-skydive/
├── plugin.json                # Antigravity 插件清单
├── mcp_config.json            # MCP Server 配置
├── assets/
│   ├── logo.svg               # 插件图标
│   ├── showcase.jpg           # 界面效果展示图
│   ├── architecture.svg       # 系统架构图
│   └── benchmark.svg          # 提速基准对比图
├── native/
│   ├── build.sh               # Swift 编译 + .app 打包 + 签名脚本
│   └── Sources/               # 原生 macOS 守护进程源码（8 个 Swift 文件）
├── server/
│   ├── mcp-server.mjs         # 零依赖 MCP Server
│   ├── live-bridge.mjs        # 可选 Gemini Live 桥接器
│   └── benchmark.mjs          # 自动化验证与基准测试
├── rules/AGENTS.md            # Antigravity 自动路由规则
├── skills/skydive/SKILL.md    # Skydive 操作手册 Skill
└── LICENSE                    # MIT
```

## License

[MIT](LICENSE) © 2026 yanglichuan
