# pi-pipe 设计 Spec

> 从 iOS 接入 macOS 上**正在运行的 pi agent session**，进入 session 继续对话。
> 架构：pi 扩展（pi-pipe）在 live pi 进程内，向 Go bridge 注册并投递 session 事件、
> 订阅远端控制；iOS 经 LAN/SSH 连 bridge，聊天式 UI 续聊。借鉴 cindy 的枢纽+客户端模型与聊天 UX。

日期：2026-12-13
状态：已批准，进入实现

## 1. 背景与目标

### 问题
通用 tmux 终端路线（本仓库前期实现）渲染脆弱、并发竞态多，体验不佳。真实需求是
「在 iOS 上接续 macOS 终端里正在跑的 pi agent 对话」，而非通用终端。

### 目标
- iOS 列出 macOS 上正在运行的 pi session，打开任一 session 查看历史并**继续对话**
- 聊天式原生 UI（消息气泡 + 可折叠工具调用 + 流式输出），非终端渲染
- 不改变用户现有 pi 跑法（tmux TUI 照常），扩展随 pi 启动接入

### 非目标（本期）
- 公网中继/任意网络漫游（cindy DeviceLink 式）——本期仅 LAN + SSH 隧道
- 远程桌面、文件传输、Orca 多 Agent 协同
- 接管/操控 pi TUI 终端本身（仅经扩展 API 交互 session）

### 关键约束（调研结论）
- pi SDK 在独立进程，**无法 attach live TUI 进程**；只能 resume session 文件（会分叉）
- pi **扩展**跑在 live pi 进程内，可 `ctx.sendUserMessage()`/`pi.sendMessage()` 注入对话、
  `pi.on(...)` 订阅全部事件、`ctx.sessionManager` 读历史、持有长生命周期资源（WS）
- 故采用「扩展 attach live 进程 + Go bridge 枢纽」混合架构

## 2. 架构与拓扑

```
pi TUI 进程①（pi-pipe 扩展, TS）──┐
pi TUI 进程②（pi-pipe 扩展, TS）──┼──WS──► pipe-bridge（Go, 本地枢纽）◄──WS── iOS App（SwiftUI）
pi TUI 进程N（pi-pipe 扩展, TS）──┘
```

三组件：
- **pi-pipe**：pi 扩展（TypeScript），每个 live pi 进程一个实例
- **pipe-bridge**：Go WS 枢纽，聚合多 session，单一对 iOS 端点
- **Pipe iOS**：SwiftUI 聊天客户端

数据流：
- 上行：扩展 `pi.on` 事件 → bridge → 订阅该 session 的 iOS
- 下行：iOS prompt/steer/abort → bridge → 对应扩展 → `ctx.sendUserMessage` 注入 live session

## 3. pi-pipe 扩展（TypeScript）

### 配置
- 经 pi 设置或环境变量：`PIPE_BRIDGE_URL`（默认 `wss://127.0.0.1:7473/ws`，见 `2026-12-23-wss-tls-design.md`）、`PIPE_BRIDGE_TOKEN`
- 未配置 token 时不启用（避免误连）

### 生命周期
- `session_start`：连 bridge WS → 发 `register`（session 元数据 + 当前分支历史）
- 订阅 `pi.on` 事件（message_start/message_update/message_end、tool_execution_start/update/end、
  agent_start/agent_end/agent_settled、turn_start/turn_end 等）→ 上行 `event`
- 订阅 bridge 下行：`prompt`→`ctx.sendUserMessage(message)`；`steer`→运行中插话；`abort`→中止
- 断线：指数退避重连，重连后重注册 + 补发当前状态

### 注册元数据
`sessionId`、`sessionName`、`cwd`、`model`（provider/id）、`sessionFile`、状态（idle/running）

### 历史
注册时附 `ctx.sessionManager.getBranch()`（当前分支 entries）；iOS 打开时 bridge 转交

## 4. pipe-bridge（Go）

### 职责
- WS 枢纽，两类连接：扩展连接、iOS 连接（同一端口，按首条消息 `role` 区分）
- session 注册表：`sessionID → {extConn, metadata, ringBuffer(近期事件), status}`
- 路由：
  - iOS `list_sessions` → 返回注册表元数据列表
  - iOS `open_session` → 标记订阅 + 补发 ringBuffer/历史
  - iOS `prompt/steer/abort` → 转发对应扩展连接
  - 扩展 `event` → 写入 ringBuffer + 广播给订阅该 session 的 iOS
  - 扩展 `register` → 建/更新注册表项；扩展断开 → 标记 offline
- 鉴权：所有连接首条消息须带正确 token
- 监听：默认 `127.0.0.1:7473`；`--listen 0.0.0.0:7473` 供 LAN
- 内存态，不持久化（session 实体在 pi 进程）

### 技术
- Go stdlib `net/http` + `github.com/coder/websocket`
- 每连接读写 goroutine + 中央 hub goroutine（channel 路由，避免锁竞争）

## 5. iOS 客户端（SwiftUI）

### 连接
- LAN 直连 `wss://<mac-ip>:7473`；或 SSH 隧道（Citadel 本地端口转发 → bridge 127.0.0.1:7473，
  WS 连转发后的本地端口）
- 配对：扫码（bridge 展示含 URL+token 的 QR）或手动输入 host/port/token

### UI
- session 列表（名称/cwd/模型/状态）→ 聊天视图
- 聊天：用户/助手消息气泡、工具调用可折叠卡片、流式增量渲染、思考块
- 输入框：发送 prompt；运行中可 steer/abort
- 复用前期 SSH 基建（Citadel）做隧道；Keychain 存配对凭据

## 6. 协议（两段 WS，JSON 行）

### 扩展 ↔ bridge
上行：
- `{type:"register", role:"extension", token, session:{id,name,cwd,model,sessionFile}, history:[entries], status}`
- `{type:"event", sessionID, event:{...pi 事件}}`
- `{type:"status", sessionID, status}`
下行：
- `{type:"prompt", sessionID, message, images?}`
- `{type:"steer", sessionID, message}`
- `{type:"abort", sessionID}`

### bridge ↔ iOS
iOS→bridge：
- `{type:"hello", role:"client", token}`
- `{type:"list_sessions"}`
- `{type:"open_session", sessionID}`
- `{type:"prompt"|"steer"|"abort", sessionID, message?}`
- `{type:"close_session", sessionID}`
bridge→iOS：
- `{type:"sessions", sessions:[metadata]}`
- `{type:"history", sessionID, entries:[...]}`
- `{type:"event", sessionID, event:{...}}`
- `{type:"status", sessionID, status}`
- `{type:"error", message}`

事件 payload 复用 pi message-types / json 事件结构（透传，bridge 不解析语义）。

## 7. 连接 / 配对 / 安全
- bridge 首启生成随机 token，存 `$XDG_CONFIG_HOME/pipe/bridge.json`（默认 `~/.config/pipe/bridge.json`；旧路径 `~/.pipe-bridge/config.json` 自动迁移）
- 扩展经 pi 设置/env 配 URL+token；iOS 扫码/手动配对，token 存 Keychain
- 本期 token 鉴权 + 本地监听；LAN 模式同网段可信；SSH 隧道加密
- 扩展以 pi 进程权限运行（仅加载可信扩展）

## 8. 会话 / 历史 / 重连
- bridge ringBuffer 缓存近期事件供 iOS 打开追平；完整历史由扩展 getBranch 提供
- 扩展断线退避重连+重注册；iOS 断线重连+重开 session
- session 实体始终在 pi 进程；bridge 重启后扩展重注册恢复

## 9. 里程碑
- **M1（walking skeleton）**：Go bridge 骨架（hub+注册表+路由）+ pi-pipe 注册/事件上行 +
  iOS 连 bridge 列出 session。验收：tmux 跑 pi（装 pi-pipe）→ bridge 收到注册 → iOS 显示该 session
- **M2**：iOS 聊天 UI + prompt 下行续聊 + 流式渲染 + 历史补发。验收：iOS 发 prompt → live pi 继续 → iOS 看到流式响应
- **M3**：SSH 隧道/LAN 发现 + 配对 + 多 session 切换 + 重连打磨

## 10. 风险
- pi 扩展 API 事件名/签名以安装版本为准（实现时核对本地 docs/源码）
- 扩展内 WS 客户端长生命周期 + pi 进程退出时的清理
- bridge 单点：本期本地单实例可接受
- iOS SSH 隧道端口转发的生命周期管理（前后台）

## 11. 仓库结构（建议）
```
pipe/
  bridge/        Go module（pipe-bridge）
  extension/     pi-pipe（TS，pi 扩展）
  ios/           SwiftUI 聊天客户端（全新 app，与旧 tmux 代码解耦；旧代码归档保留）
  docs/superpowers/specs/
```