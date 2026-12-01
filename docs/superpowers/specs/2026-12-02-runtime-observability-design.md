# wg-user 0.3.3 — 运行时可观测性与自愈设计

> **状态:** 已批准的设计（用户确认"全做"）。实现计划见
> `docs/superpowers/plans/2026-12-02-runtime-observability.md`。
> **日期:** 2026-12-02

## 1. 背景：两次事故，同一个盲区

0.3.1（Android 无法解析主机名）和 0.3.2（daemon 被 app cgroup 冻结）在手机上的
表现完全一样：

```
wg-user: running (pid N)
transport: wss://… (connecting)      ← 或者 connected，但数据面不通
```

进程活着、pidfile 有效、`run/state` 也在，但从这个文件里**无法判断它是健康还是
已经僵住**。两次都是靠 `wchan`、`/proc/<pid>/cgroup` 和手动抓日志才定位的。

0.3.2 部署后连续运行 16 天的现场快照，把四个具体缺口量出来了：

| 现象 | 实测 |
|---|---|
| `run/state` 无法证明存活 | `updated` 停在 2 小时前（它只在**内容变化**时重写），与"僵死 2 小时"不可区分 |
| 日志被噪音占满 | `log/wg-user.log` 185 KB，其中 1503+445+346+334+198 行是 `Resolving address for …`，真正的错误被埋掉；且无上限、无轮转 |
| watcher 只管配置 | 每 5 s 只比较配置 cksum；daemon 崩溃/僵住时不会有人拉起 |
| CI 与本地不一致 | CI 跑 `go vet + go test`（**无 `-race`**）；`go-version: '1.26.x'` 实际取到 1.26.11，而 `.tool-versions` 钉 1.26.5 —— 发布资产与本地构建字节不同 |

## 2. 目标

1. "活着但没在跑"必须在一个命令里可见（`wg-user status` 与 WebUI）。
2. 传输失败必须带文本，而不只是一个状态词。
3. 无人值守时 daemon 死掉/僵住能自愈，且**绝不**复活用户主动停掉的服务。
4. 日志重新成为可用证据：噪音降级、大小有界。
5. CI 与本地工具链一致，PR 阶段就执行 race 检测。

## 3. 非目标

- 不做远程遥测、不上报任何数据。
- 不改传输协议，不动 `[Transport]` 的任何配置键。
- 不把真机冒烟脚本并入本版（P4 单列）。
- 不改 `run/state` 既有键的**顺序与含义**（只追加）。

## 4. 设计

### 4.1 `run/state` 新键（追加，顺序固定）

```
pid=1234
transport=wstunnel
transport_state=connected
transport_detail=wss://example.com:443
transport_error=                ← 新：空串 = 当前连接正常/尚未失败
updated=1763000000              ← 语义不变：最后一次"内容变化"
heartbeat=1763000040            ← 新：最后一次写入，每 10 s 一次
```

- `transport_error`：单行、≤200 字符、**去掉 URL 里的 userinfo**（`wss://user:pass@host` → `wss://host`）、换行折成空格。连接成功时清空。
- `heartbeat`：daemon 每 10 s 至少写一次文件；内容不变也写。
- 兼容：`state.Read` 本来就忽略未知键，旧 0.3.2 读新文件不受影响；新代码读旧文件时两个新键缺省（空串 / 零值）。
- **不**把 `updated` 改造成心跳：shell 与 WebUI 已把它当"最后变化"，语义漂移会误报。

### 4.2 传输错误文本

`internal/wstunnel` 记录"最近一次拨号/握手失败"（`LastError()`），由 daemon 写进
state。覆盖三类：拨号失败（DNS/TCP/TLS）、升级被拒（`bad handshake` 必须带上服务端
返回的状态与原因）、已发布连接断开（`failConn` 的 cause）。成功拨号后清空。

不做完整 logger：日志与状态会产生两份互相漂移的真相，而"为什么连不上"用一条
错误就能回答。

### 4.3 `status` 输出契约

在既有的 `transport:` 行之后追加，顺序固定：

```
last error: <text>          ← 仅当 transport_error 非空
heartbeat: <N>s ago         ← 仅当 heartbeat 键存在（旧 daemon 不打印）
```

- 心跳年龄 > 45 s → `WARN`："daemon heartbeat is Ns old; it may be frozen or wedged"。
- 年龄为负（时钟回拨）→ 夹到 0。
- 心跳键缺失（0.3.2 的 state 文件）→ 不打印、不告警：由 `healthcheck` 判为 `stale`，交给 watchdog 重启一次即可自愈。

### 4.4 `wg-user healthcheck` 契约

新子命令，向 stdout 打一个词，退出码如表：

| 词 | 条件 | 退出码 |
|---|---|---|
| `healthy` | pidfile 指向本模块 daemon，且心跳年龄 ≤ 45 s | 0 |
| `stopped` | `run/stopped` 存在（用户主动停） | 0 |
| `dead` | pidfile 缺失/进程不在/不是我们的 | 1 |
| `stale` | 进程在，但心跳缺失或 > 45 s | 1 |

阈值可用环境变量 `WGU_HEARTBEAT_TIMEOUT`（秒，默认 45）覆盖，供测试与调试使用。
这个词表就是 watchdog、脚本与测试之间的接口，不再新增第五种。

### 4.5 watchdog（自愈）

- 新增 `common/watchdog.sh`（随 `common/` 打包）。`service.sh` 每次启动时把它
  `cp` 成 `$ROOT/wg-user-reload` 再 `nohup` 执行 —— **文件名沿用旧名**，因此
  `uninstall.sh` 的 `watcher_is_ours`、`run/watcher.pid`、相关文档与测试都不需要改。
- 循环（`WGU_RELOAD_INTERVAL`，默认 5 s）：
  1. 配置 cksum 变化：`stopped` 状态只记一行日志不启动，否则 `wg-user reload`（它
     自带 configtest 与重启）。
  2. 否则 `health=$(wg-user healthcheck)`：`healthy|stopped` 清零失败计数；
     `dead → wg-user start`；`stale → wg-user restart`。
- 退避：连续失败 5 → 10 → 20 → 40 → 60 s（`WGU_BACKOFF_MAX` 可覆盖），成功即复位。
- 日志只在**状态词变化**或动作发生时写，避免每 5 s 刷一行。

### 4.6 停止哨兵与启动互斥

- `run/stopped`：`wg-user stop` 成功写入；`wg-user start` 开头删除（用户要求启动）。
  它让 watchdog 不会复活用户主动停掉的服务，也让"配置文件在停止期间被改"不触发启动。
  它是运行期状态，重启后由 `service.sh` 的 `start` 清除（开机自启策略不变）。
- watchdog 让 `start` 可能并发（watchdog 与用户 manual restart），因此在 `cmd_start`
  与 `cmd_stop` 内加 `run/lock`：`mkdir` 原子创建 + 写入持有者 pid，拿不到就轮询
  5 s（50 × 0.1 s）；持有者 pid 已死则视为陈旧锁删除后重试；超时返回 1 并记录
  "another wg-user command is running"。`restart`/`reload` 复用 start/stop，
  不嵌套加锁。

### 4.7 日志策略

- 非 `-v` 时，把 stdlib `log` 输出中**包含** `Resolving address for ` 的行丢弃；
  其余照旧透传。实现为 `io.Writer` 包装（wireproxy/netstack 用标准库 `log`，
  不经过我们的 `wgdevice.Logger`）。writer 必须返回 `len(p)`，否则标准库日志会
  报短写。
- `cmd_start` 在截断日志前检查大小：> 1 MiB 就 `mv` 成 `wg-user.log.1`（只保留一份）。

### 4.8 CI 与工具链

- 新增 `.go-version`（内容 `1.26.5`），两个 workflow 改用
  `go-version-file: .go-version`。
- `make test-race: go test -race ./...`；CI 在 `make test` 之后执行。
- `make verify` 断言 `.go-version` 与 `.tool-versions` 的 `golang` 行一致，防止两处
  再次漂移。

### 4.9 WebUI

- 从 `wg-user status` 的输出现有解析里再取两行：`last error:` 与
  `heartbeat: <N>s ago`（并把这两行从 `meta` 的拼接里排除）。
- Transport 行下方：有错误时显示 `Last error: …`（rose 色，与状态点一致）；
  心跳 > 30 s 时显示"Ns 无心跳，进程可能已被冻结"（rose 色）。
- i18n 新增两个键（en/zh）：`transport.lastError`、`transport.stale`。

## 5. 被否决的方案

| 方案 | 否决原因 |
|---|---|
| 复用 `updated` 当心跳 | 破坏"最后变化"语义，0.3.2 的 shell/WebUI 会误读 |
| 给传输层加完整 logger | 日志与状态两份真相会漂移；一条 `lastErr` 足够回答问题 |
| 调 wireproxy 的日志级别 | 那是上游共享的 stdlib logger，无法只压某条消息 |
| 保留 `service.sh` 内嵌 heredoc | 无法被 `make verify` 语法检查，也无法单测 |
| 用 `flock(1)` 做互斥 | Android toybox 不保证提供；`mkdir` 的原子性足够 |
| watchdog 复活一切 | 会让用户 `stop` 后 5 秒又被拉起，必须配合停止哨兵 |

## 6. 验收标准

- `make test` / `make test-race` / `make verify` / `pnpm run check` /
  `make clean && make package` 全绿。
- 真机（Android 13 / KernelSU）：
  - `wg-user status` 打出 `heartbeat: Ns ago`，连接失败时打出 `last error:`；
  - `kill -STOP <pid>` 后 ~45 s，`status` 告警且 watchdog 在退避后 `restart`；
  - `wg-user stop` 之后 watchdog 不复活；
  - 修改 `etc/wireproxy.conf` 仍能自动 reload；
  - 冷启动后 daemon + watchdog 都在，模式与升级前一致。
