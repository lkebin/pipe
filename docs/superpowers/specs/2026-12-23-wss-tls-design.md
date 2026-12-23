# bridge 启用 wss（TLS）设计 Spec

> 把三端之间的传输从明文 `ws://` 切到 `wss://`，防止局域网抓包泄露 token 与会话内容。
> 证书策略参考 gost：`-tls-cert` / `-tls-key` 可指定证书，缺省在启动时内存里随机生成自签证书。

日期：2026-12-23
状态：待评审

## 1. 背景与目标

### 问题
当前 bridge 只提供明文 `ws://`，连接建立后首帧发送 token 及后续全部会话内容都以明文
在局域网传输。同网段抓包即可拿到 token 并接管会话（可读全部会话、可向 pi agent 下发指令，
等价本机操作）。token 本身强度足够（192 bit），弱点在传输层。

### 目标
- bridge 在同一端口只提供 TLS（`wss://`），不再有明文 `ws://`
- 三端（bridge / pi 扩展 / iOS App）同步改造，任一 IP 地址都能访问 bridge
- 不引入证书目录、不要求用户手工生成证书；需要时可用参数指定外部证书

### 非目标（本期）
- 证书校验/防中间人：iOS 端明确选择「只加密不验证」（可接受任意自签证书）；
  扩展端用进程内 TOFU pin（见 §4），不做跨进程证书固定
- 证书轮换/续期管理、mTLS、客户端证书
- 公网中继、协议版本协商（Bonjour TXT `proto=1` 保持不变）
- 旧明文客户端的兼容（属于个人工具，三端一起升级）

## 2. 证书策略（参考 gost）

- 新增命令行参数：`-tls-cert <path>` 与 `-tls-key <path>`，**必须成对出现**；
  提供则用 `tls.LoadX509KeyPair` 加载，加载失败启动报错退出。
- 缺省（两者都未提供）：启动时在**内存**中生成自签证书，**不写磁盘**：
  - 密钥：ECDSA P-256
  - `CN=pipe-bridge`，SAN：`localhost`、`127.0.0.1`、`::1`、当前主机名（`hostname` 与
    `hostname.local`），以及启动时本机所有非 loopback 接口 IP（IPv4/IPv6），
    这样通过任一当前 IP 访问 bridge 都能通过主机名校验
  - 有效期 10 年（与 gost 一致），`ExtKeyUsageServerAuth`
- 因为随机证书每次启动都变，客户端**不得**跨重启固定证书；客户端策略见 §4 / §5。
- 日志只打印「TLS 启用（随机自签 / 指定文件）」，不打印私钥；不新增打印指纹的要求。

## 3. bridge（Go）

- `bridge/main.go`：
  - 新增 `-tls-cert`、`-tls-key` flag 并校验成对出现。
  - 统一走 TLS 监听：`tls.Listen("tcp", *listen, tlsCfg)` + `http.Serve`；路由仍只有 `/ws`，
    `websocket.Accept` 逻辑不变（保留 `InsecureSkipVerify: true` 以接受任意 Origin）。
  - 启动日志更新：说明当前为 TLS（随机自签 / 指定证书文件）。
- 新增 `bridge/certs.go`：随机自签证书生成（`GenerateSelfSignedCert()`），以及从
  `-tls-cert/-tls-key` 加载证书的辅助函数；便于单测。
- 顺手硬化：`hub.go` 中 `m.Token != h.token` 改为
  `subtle.ConstantTimeCompare([]byte(m.Token), []byte(h.token)) == 1`。
- 不改：`messages.go`、`bonjour.go`（`proto=1` 保持）、`conn.go` 的读写逻辑。

## 4. pi 扩展（`extension/pi-pipe.ts`）

- 默认 URL 改为 `wss://127.0.0.1:7473/ws`；`PIPE_BRIDGE_URL` 与 `~/.pipe-bridge/config.json`
  的 `url` 仍可覆盖，行为不变。
- 因为证书每次 bridge 启动都变，扩展不能内置固定证书；又因为 pi 扩展跑在 pi 的同一 Node
  进程里，不能动进程级 TLS 状态；而 Node 内置全局 `WebSocket` 不支持按连接传 TLS 参数
  （nodejs/node#58792 已 closed as not planned）。因此改用 npm 依赖 `undici` 的 `WebSocket`，
  通过 per-connection `dispatcher` 传 TLS 配置：
  1. 连接前用 `tls.connect({host, port, rejectUnauthorized: false})` 取对端证书 DER，转成 PEM（TOFU）；
  2. `new Agent({ connect: { ca: pem } })` + `new WebSocket(url, { dispatcher: agent })`
     连 `wss://<host>:<port>/ws`；证书链与主机名照常校验（依赖 §2 写入 SAN 的本机 IP /
     `localhost` / `127.0.0.1`）；
  3. 连接关闭/失败时销毁该 Agent，重连时重新执行 1–2。
- **不改动任何进程级 TLS 状态**：不调 `tls.setDefaultCACertificates`，不覆盖
  `tls.checkServerIdentity`，不用 `NODE_TLS_REJECT_UNAUTHORIZED=0`。
- 依赖管理：`extension/package.json` 声明 `undici`；`extension/node_modules/` 加进 `.gitignore`；
  `make install-ext` 在缺少 `node_modules/undici` 时自动 `npm install`。
  （pi 扩展经 jiti 加载，支持从扩展目录的 `node_modules` 解析依赖。）
- bridge 重启导致证书变化时，`wss` 握手失败 → 重新执行 TOFU 再重连，沿用现有指数退避
  （`reconnectDelay`）；TOFU 步骤失败按普通连接失败处理。
- 局限（已知并接受）：首次取证书不验证对方身份，安全性等同 iOS 端的「只加密不验证」；
  连接建立后这条连接只信任当前这张证书；若 bridge 启动后新增了 IP（如后连的 VPN），
  该 IP 不在 SAN 里，扩展需连 SAN 内的地址（默认 `127.0.0.1`）或重启 bridge。

## 5. iOS（`ios/Pipe/BridgeClient.swift`）

- 连接 URL：`ws://\(host):\(port)/ws` → `wss://\(host):\(port)/ws`。
- `URLSession` 配置 `URLSessionDelegate`，在
  `urlSession(_:didReceive:completionHandler:)` 中处理 `NSURLAuthenticationMethodServerTrust`
  challenge，直接 `.useCredential(URLCredential(trust: trust), for: challenge)` 放行任意证书
  （`URLSessionWebSocketTask` 复用同一 delegate）。其余 auth 类型走默认处理。
- 证书指纹不做任何校验（方案 B）；保存的 `BridgeProfile`（host/port/token）结构不变，
  旧配置直接可用。

## 6. 其他改动

- `Makefile`：`run-bridge` 保持 `0.0.0.0:7473`；help/注释中补充 `-tls-cert/-tls-key` 说明。
- 更新 `docs/superpowers/specs/2026-12-13-pi-pipe-design.md` 中提及 `ws://` 的默认值描述
  （指向本 spec）。
- 删除 `bridge/web/` 已完成（上一改动），本 spec 不涉及。

## 7. 测试

- Go（`bridge/certs_test.go`）：
  - `GenerateSelfSignedCert()` 生成的证书可被 `tls.X509KeyPair` 解析，SAN 含
    `localhost` / `127.0.0.1` / `::1`，有效期约 10 年；
  - 启动 TLS 监听（随机证书）后用 `websocket.Dial`（`tls.Config{InsecureSkipVerify: true}`）
    连 `/ws` 完成一次 hello/hello_ack，验证 TLS 链路可用；
  - `-tls-cert/-tls-key` 参数成对校验（只给一个应报错）。
- 现有 `go test -race ./...`、`hub_test.go` 应保持通过（走 httptest 明文，不涉 TLS）。
- iOS：`make test-unit` 通过；`BridgeClient` URL 改为 `wss://` 后现有单测不受影响，
  如有 URL 断言则同步更新；`make test-ios` 覆盖基本连接流程。
- 扩展：无测试框架，手工验证——启动 bridge（默认随机证书）、运行 pi 会话，
  确认扩展日志出现 wss 连接并注册成功；重启 bridge 后扩展能自动重连。
- 端到端：iOS 模拟器/真机连 `wss://<LAN IP>:7473/ws` 正常收发会话。
