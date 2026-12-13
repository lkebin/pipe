# Mux — 设计笔记

> iOS 上的 tmux 原生客户端：通过 SSH 连接远程服务器，以 tmux control mode 接入已有 session，
> 用原生 UI 呈现 session/window/pane。参考 Rex（superlogical.com/rex）的产品设计，
> 差异点：后端复用用户已有的 tmux，零服务端安装。

## 已确认的产品决策

| 项 | 决策 |
|---|---|
| 定位 | App Store 上架产品，面向开发者 |
| 集成方式 | tmux control mode（`tmux -CC`），原生渲染 session/window/pane，不显示 tmux 状态栏 |
| v1 功能 | 完整管理：新建/拆分/关闭/重命名 session/window/pane + 输入 + 滚动历史 + 断线自动重连 |
| SSH | 密码 + 私钥（导入 / 生成 Ed25519），Keychain 存储，host key TOFU；v1 不做 ProxyJump、不做 QR 配对 |
| 程序状态 | v1 仅用 tmux 原生信号（activity / bell / pane_current_command），不做状态推断 |
| 设备 | iPhone + iPad 通用；软键盘辅助键条（Esc/Ctrl/Tab/方向键等）+ 硬件键盘 |

## 技术栈

- **UI**：SwiftUI（管理界面）+ UIKit 桥接（终端视图）
- **终端仿真**：**官方 libghostty-vt 1.1.0**（预编译 xcframework，macOS/iOS/模拟器，headers+modulemap，
  binaryTarget + 官方 SHA256 checksum）。自研薄封装 `MuxTerminal.VTerminal`（每 pane 一个实例）
- **渲染**：自研 CoreText UIView（增量 dirty 行提取 + 同式 run 合并绘制）；输入编码用 libghostty-vt
  key encoder（含 application cursor keys / modifyOtherKeys / Kitty 协议）
- **SSH**：Citadel（SwiftNIO SSH，纯 Swift，async/await）。SSH 层置于协议接口之后，必要时可换 libssh2
- **control mode 客户端**：自研（MuxCore 包，可在 macOS 上单测）

> 选型演进：SwiftTerm（M1）→ libghostty-vt（M1.5，已移除 SwiftTerm）。
> 依据：官方 iOS 支持 + 官方预编译二进制（无 Zig、无第三方 fork）+ 稳定 C ABI +
> 生产先例（t3code/spectty/shrew）。remux（h3nock/remux，直接竞品）用的是第三方 fork
> 的全栈 GhosttyKit，我们走官方 vt 路线，依赖链更短。

## 架构

```
iOS App (SwiftUI + SwiftTerm)
    │  订阅通知 / 调用命令
MuxCore.TmuxControlClient (actor)
    │  命令 FIFO + %begin/%end 响应匹配；通知 AsyncStream
ControlModeParser（纯函数式增量解析，可单测）
    │  字节流
SSHTerminalTransport 协议 ← CitadelSSHTransport（withPTY 双向流）
    │  SSH
远程服务器 tmux -CC
```

### 尺寸适配（tmux 是布局的唯一事实来源）

1. app 按字体度量算出终端区域 cols × rows
2. 发送 `refresh-client -C cols,rows`
3. tmux 重算布局，推送 `%layout-change`
4. app 按 tmux 给出的 pane 位置/尺寸渲染
5. 旋转/字号变化 → 重复 1-4

注意：多客户端同时 attach 时 `window-size` 选项决定尺寸策略；小屏拆分有最小 pane 尺寸限制。

### control mode 协议要点（tmux 3.7c man page）

- 命令以换行结尾发送；每条命令产生一个 `%begin time num flags` … `%end/%error time num flags` 输出块
- 通知不会出现在输出块内部；`%output %pane value` 中 value 将不可打印字符与反斜杠转义为八进制 `\xxx`
- 关键通知：%output / %extended-output / %window-add / %window-close / %window-renamed /
  %window-pane-changed / %layout-change / %session-changed / %session-renamed / %sessions-changed /
  %session-window-changed / %client-detached / %exit / %pane-mode-changed / %pause / %continue
- 输入用 `send-keys -t %pane -H <hex>`；初始 pane 内容用 `capture-pane -p -e -t %pane`，
  滚动历史用 `capture-pane -S -N`

## 里程碑

- **M1 walking skeleton** ✅：脚手架 + SSH 连接 + control mode 解析 + attach 单 pane 渲染/输入
- **M1.5 仿真层迁移** ✅：官方 libghostty-vt + 自研 CoreText 渲染，移除 SwiftTerm；
  本地测试服务器（tools/TestServer，Citadel SSH + 真 PTY 跑真 tmux）模拟器端到端验证通过
- **M2** ✅：多 window/pane 原生布局（tmux layout 解析 + pane 容器）+ window 标签栏 +
  管理操作（新建/拆分/关闭/重命名）+ 焦点边框 + activity 指示；模拟器端到端验证
  （拆分/新建 window/重命名均从 Mac 侧驱动验证同步）
- **M3**：自动重连、Keychain/host 管理 UI、键盘辅助条、iPad 适配打磨

### M2 已知瑕疵（待修）

- 初始 capture-pane 内容重排时可能残留旧提示符行；偶发首个 ESC 丢失（实时 %output 渲染正常）
- 滑动切换 pane / pane map / 点按焦点已接线，待交互验证

## M2.1 单 pane 优先 UX（iPhone，参考 remux）

- **compact 默认单 pane 全屏**：对显示的 pane `resize-pane -Z`（zoom），终端拿完整 cols×rows。
  切换 pane = select-pane + zoom（已 zoom 于别的 pane 时需两次 -Z：先 unzoom 再 zoom）
- **pane 条**：pane>1 时标签栏下一行 chips（窗口内序号:当前命令），点按切换
- **左右滑 = 切 pane**（compact 单 pane 模式）；window 切换走标签栏点按
- **pane map**：工具栏网格按钮 → unzoom → 复用 M2 原生多 pane 布局 → 点 pane 选中+zoom 返回
- **iPad（regular）不变**：同屏多 pane
- **zoom 释放**：app 退后台 / 断开 / 开 pane map / **检测到本 session 其他客户端输入活动**
  （zoom 期间每 3s 轮询 `list-clients -t <session>` 的 client_activity，桌面比手机新→释放）；
  手机显式交互（点按/滑动/回前台）重新 zoom。避免与桌面抢 zoom。
- 状态跟踪：window_zoomed_flag（list-windows）+ %layout-change flags 的 **Z**（注意 * 是当前窗口不是 zoom）
- **zoom 所有权**：attach 时若窗口已被 zoom（上一实例遗留）也认领，以便释放；桌面活动释放时
  同时切到 pane map 总览，手机显示与桌面一致的拆分

## 自动化模拟器测试

- `scripts/run_ui_tests.sh`：自动起本地真 tmux 测试服务器 + 预置双 pane session + 跑 XCUITest
- `MuxUITests`：连接/单 pane+pane 条、滑动切 pane、pane map 切换、输入、新建 window
  （通过 accessibility identifier/value 断言；terminalContainer.value=显示的 pane id）
- 桌面活动释放 zoom：脚本驱动第二个 tmux 客户端输入 + 观察 zoomed 标志 + 截图验证

## 已知风险

- control mode 的协议边角（pause/extended-output、多客户端尺寸协商）需要真实服务器验证
- SwiftTerm 渲染性能上限（iPhone 场景预计足够，必要时隔离仿真层可替换）
- iOS 后台挂起导致 SSH 断开 → 前台自动重连 + 重新 attach + capture-pane 恢复现场（M3）