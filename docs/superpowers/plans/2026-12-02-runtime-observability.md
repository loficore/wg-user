# wg-user 0.3.3 运行时可观测性与自愈 — 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让"活着但没在跑"的 daemon 在一个命令里可见（心跳 + 最后错误），让 daemon 死掉/僵住时能自愈且不复活用户主动停掉的服务，把日志从噪音里救回来，并让 CI 与本地工具链一致。

**Architecture:** 状态文件追加 `transport_error` 与 `heartbeat` 两个键，daemon 每 10 s 至少写一次；`internal/wstunnel` 暴露一条 `LastError()`；CLI 增加 `healthcheck` 子命令，把"进程在不在 / 心跳新不新"压缩成一个词（`healthy|stopped|dead|stale`）。`service.sh` 从一个随包发布的 `common/watchdog.sh` 复制出 `wg-user-reload`，它既处理配置变更，也按 healthcheck 的结果自愈；`run/stopped` 哨兵与 `run/lock` 保证"不复活主动停止"和"不双开"。

**Tech Stack:** Go 1.26（无 cgo）、POSIX sh（Android `/system/bin/sh` 即 mksh）、Preact + TypeScript（WebUI）、GitHub Actions。

**Spec:** `docs/superpowers/specs/2026-12-02-runtime-observability-design.md`

## Global Constraints

- Go 模块路径 `github.com/loficore/wg-user`；**不新增任何依赖**（只用标准库）。
- 交叉编译仍是 `GOOS=linux CGO_ENABLED=0`；`-race` 只用于宿主机测试。
- 所有 shell 是 POSIX sh（mksh）：不用 `local`、`[[ ]]`、数组、`flock(1)`；`sleep 0.1` 可用。
- `run/state` 的键顺序是契约：`pid, transport, transport_state, transport_detail, transport_error, updated, heartbeat`。只允许**追加**，既有键的语义不得改变。
- 心跳间隔 `10s`；stat 阈值 `45s`（`WGU_HEARTBEAT_TIMEOUT` 可覆盖）；watchdog 间隔 `5s`（`WGU_RELOAD_INTERVAL`）；退避上限 `60s`（`WGU_BACKOFF_MAX`）；日志轮转阈值 `1048576` 字节；错误文本上限 `200` 字符。
- `healthcheck` 的词表就是 `healthy|stopped|dead|stale`，不新增第五种；退出码 `healthy|stopped=0`，`dead|stale=1`。
- CI 三个必需检查的**显示名**不得改动（分支保护按显示名匹配）：`Shell + packaging checks`、`WebUI (tsc + build + smoke test)`、`wireproxy (4 arches)`。
- `module.prop:version` 必须等于 `webui/package.json:version`（CI 会比对）。本版 `0.3.3` / versionCode `9`。
- 每个任务一个提交：`jj describe -m "<type>: <scope>"` 然后 `jj new`；不直推 `main`，一切走 PR（见 `CONTRIBUTING.md`）。

## Review Focus

1. **升级后旧 daemon 写的 state 没有 `heartbeat`**（0.3.2 还在跑、没重启）：既不能当成 `healthy`，也不能被 `status` 误报成"冻结"而吓人。由 Task 4（`status` 缺键不打印、不告警）与 Task 5（`healthcheck` 判 `stale` → watchdog 重启一次即自愈）的测试锁定。
2. **用户主动 `stop` 之后 watchdog 复活服务**：`run/stopped` 哨兵必须同时挡住"自愈"和"配置变更触发的 reload"。由 Task 6 用例 d 锁定。
3. **watchdog 与用户手动 `restart` 并发 → 双开**：`run/lock` 必须让并发的 `start` 只有一个成功。由 Task 6 用例 g 锁定。
4. **心跳写入不得推进 `updated`**：`updated` 代表"内容变化"，若被心跳带着前进，脚本/WebUI 会把长时间稳定的连接误判成刚变化。由 Task 3 的 `TestDue` 与 `TestRealMain_WritesHeartbeatWhileIdle` 锁定。
5. **日志过滤吞掉真实错误或返回短写**：wireproxy 的解析噪音要被丢掉，其它标准库日志必须原样透传，且 `Write` 必须返回 `len(p)`（否则标准库日志会打印短写错误）。由 Task 3 的 `TestChatterFilter*` 锁定。

---

## File Structure

**新增**

| 文件 | 职责 |
|---|---|
| `common/watchdog.sh` | 随包发布的监督脚本；`service.sh` 复制成 `$ROOT/wg-user-reload` 后执行 |
| `test/shell/watchdog_test.sh` | 用假模块根与 stub CLI 驱动监督脚本的各个分支 |
| `.go-version` | CI 与本地共用的 Go 版本来源（`1.26.5`） |

**修改**

| 文件 | 改动 |
|---|---|
| `internal/state/state.go` | 两个新键 + 文档 |
| `internal/wstunnel/client.go` | `LastError()`、错误清洗、三个写入点 |
| `cmd/wg-user/main.go` | 心跳轮询、错误进 state、解析噪音过滤 |
| `wg-user` | `status` 新行、`healthcheck`、日志轮转、`run/stopped`、`run/lock` |
| `service.sh` | 用 `common/watchdog.sh` 替换内嵌 heredoc |
| `Makefile` | `test-race`、`.go-version` 一致性检查、把新测试加入 `verify` |
| `.github/workflows/ci.yml`、`release.yml` | `go-version-file`、race 步骤 |
| `webui/src/App.tsx`、`webui/src/i18n/{en,zh}.ts`、`webui/test/smoke.mjs` | 显示最后错误与心跳停滞 |
| `module.prop`、`webui/package.json`、`docs/*` | 版本、CHANGELOG、架构与排障文档 |

---

### Task 1: state 文件新增 `transport_error` 与 `heartbeat`

**Files:**
- Modify: `internal/state/state.go`
- Test: `internal/state/state_test.go`

**Interfaces:**
- Produces: `state.State.TransportError string`、`state.State.Heartbeat time.Time`
- Produces: 写入顺序 `pid, transport, transport_state, transport_detail, transport_error, updated, heartbeat`
- Consumes: 无（Task 3、Task 4 依赖这里的键名与顺序）

- [ ] **Step 1: 改测试，先让它失败**

在 `internal/state/state_test.go` 里：

1. 把 `TestWrite_Format` 期望的整串改成七行（`transport_error=` 在 `updated` 之前、`heartbeat=` 在最后）。
2. 新增：

```go
func TestWriteRead_TransportErrorAndHeartbeat(t *testing.T)          // 往返：/uid_… 之类的文本、非零 Heartbeat
func TestWrite_RejectsNewlineInTransportError(t *testing.T)          // "\n" 必须返回错误
func TestRead_OldFileWithoutNewKeys(t *testing.T)                     // 只有五个旧键的文件 Read 成功，两字段为零值
```

- [ ] **Step 2: 运行，确认失败**

Run: `go test ./internal/state -run 'TestWrite_Format|TestWriteRead_TransportErrorAndHeartbeat|TestWrite_RejectsNewlineInTransportError|TestRead_OldFileWithoutNewKeys' -v`
Expected: FAIL（`transport_error` 缺失、字段不存在导致的编译错误）

- [ ] **Step 3: 实现**

`internal/state/state.go`：

- 常量 `keyTransportError = "transport_error"`、`keyHeartbeat = "heartbeat"`。
- `State` 加两个字段，注释写清：`TransportError` 空串表示"当前连接正常或尚未失败"，`Heartbeat` 是"最后一次写入"，而 `Updated` 仍是"最后一次内容变化"。
- `Write` 的格式串与参数按新顺序；`TransportError` 与 `TransportDetail` 一样拒绝换行（同一条错误信息 + 各自键名）。
- `Read` 增加两个 case：`transport_error` 直接赋值；`heartbeat` 用 `strconv.ParseInt`，非法值返回 `state: %s: invalid heartbeat %q`。
- 包注释里的示例改成七行。

- [ ] **Step 4: 运行，确认通过**

Run: `go test ./internal/state -v`
Expected: PASS（含既有 `TestWrite_IsAtomic`、`TestWrite_UsesMode0644`）

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(state): add transport_error and heartbeat keys"
jj new
```

---

### Task 2: `wstunnel.Client.LastError()`

**Files:**
- Modify: `internal/wstunnel/client.go`
- Test: `internal/wstunnel/client_test.go`

**Interfaces:**
- Produces: `func (c *Client) LastError() string` —— 最近一次失败的单行文本，`""` 表示当前尝试未失败；≤200 字符；不含 URL userinfo
- Produces: `func sanitizeError(msg string) string`（包内）
- Consumes: 无（Task 3 依赖 `LastError()`）

- [ ] **Step 1: 写失败测试**

`internal/wstunnel/client_test.go`：

```go
func TestLastError_EmptyBeforeAnyDial(t *testing.T)      // New(Config{...}).LastError() == ""
func TestLastError_SetOnDialFailure(t *testing.T)        // 指向一个关闭端口的 URL，Run 起来后 LastError() 非空且含 "wstunnel:"
func TestLastError_ClearedAfterConnect(t *testing.T)     // 用既有的假服务端 helper：先失败一次再放行，成功后 LastError() == ""
func TestLastError_SanitizesUserinfo(t *testing.T)       // sanitizeError("wstunnel: dial wss://u:p@h:1/x: boom") 不含 "u:p@"
func TestLastError_TruncatesToOneLine200Bytes(t *testing.T) // 含 "\n\t" 的长字符串 → 单行、≤200 字节、以 "…" 结尾
```

- [ ] **Step 2: 运行，确认失败**

Run: `go test ./internal/wstunnel -run 'TestLastError' -v`
Expected: FAIL（`LastError` 未定义）

- [ ] **Step 3: 实现**

`internal/wstunnel/client.go`：

- `Client` 加 `lastErrMu sync.Mutex` 与 `lastErr string`。
- `LastError()` 取锁读；`setLastError(err error)` 在 `err == nil` 时清空，否则存 `sanitizeError(err.Error())`。
- `sanitizeError`：`strings.Map` 把 `\r`/`\n`/`\t` 变空格；正则 `(wss?://)[^/@\s]+@` → `$1`；超过 200 字节按 UTF-8 边界截断并追加 `…`。
- 写入点：
  - `Run` 中 `dialOnce` 返回错误、且不是 `ctx.Err()`/`net.ErrClosed` 的分支 → `c.setLastError(err)`（永久错误也写，因为调用方随后会退出）；
  - `Run` 中 `dialOnce` 成功的分支 → `c.setLastError(nil)`；
  - `failConn` 发布 `readErr` 处 → `c.setLastError(fmt.Errorf("connection lost: %w", cause))`。

- [ ] **Step 4: 运行，确认通过**

Run: `go test ./internal/wstunnel -v`（含既有 supervisor/dial 测试，确认没破坏状态机）

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(wstunnel): expose the last dial or handshake error"
jj new
```

---

### Task 3: daemon 写心跳与错误、压掉解析噪音

**Files:**
- Modify: `cmd/wg-user/main.go`
- Test: `cmd/wg-user/main_test.go`

**Interfaces:**
- Consumes: `state.State{TransportError, Heartbeat}`（Task 1）、`Client.LastError()`（Task 2）
- Produces: `const heartbeatEvery = 10 * time.Second`（包级 **var**，测试可缩短）
- Produces: `func due(prev, cur state.State, lastWrite, now time.Time) bool`
- Produces: `func writeState(path string, s state.State) error`（替换原来的四参数版本）
- Produces: `type chatterFilter struct { w io.Writer; verbose bool }`，`func (f *chatterFilter) Write(p []byte) (int, error)`

- [ ] **Step 1: 写失败测试**

`cmd/wg-user/main_test.go`：

```go
func TestDue(t *testing.T)                                    // 表驱动：状态变化→true；错误变化→true；同状态 9s→false；同状态 10s→true
func TestChatterFilter(t *testing.T)                          // 非 verbose 丢 "… Resolving address for x"，verbose 保留；其它行必留；返回值恒为 len(p)
func TestRealMain_WritesHeartbeatWhileIdle(t *testing.T)      // heartbeatEvery=50ms；off 模式跑 ~300ms；Read 到 heartbeat 增加且 updated 不变
```

`TestRealMain_WritesHeartbeatWhileIdle` 用 `testdata` 里现成的 off 模式配置（参考 `TestRealMain_WritesAndRemovesStateFile` 的写法），断言两次 `state.Read` 的 `Heartbeat` 严格增大、`Updated` 相等。

- [ ] **Step 2: 运行，确认失败**

Run: `go test ./cmd/wg-user -run 'TestDue|TestChatterFilter|TestRealMain_WritesHeartbeatWhileIdle' -v`
Expected: FAIL（未定义）

- [ ] **Step 3: 实现**

`cmd/wg-user/main.go`：

- `run()` 开头（`parseOptions` 之后）：`log.SetOutput(&chatterFilter{w: stderr, verbose: opts.verbose})`，注释说明噪音来自 `wireproxy@v1.1.3/routine.go:124` 的标准库 `log.Printf("Resolving address for %s\n", …)`，而我们的 `wgdevice.Logger` 直接写 `stderr`，两者互不影响（wireproxy 全库没有 `log.Set*`，不会覆盖我们的设置）。
- `chatterFilter.Write`：非 verbose 且包含 `Resolving address for ` → 返回 `len(p), nil`；否则写底层再返回底层结果（短写时返回真实字节数）。
- 轮询器移出 `if client != nil`：两种模式都跑；每秒 tick，`cur := state.State{...}`，`errText` 在 client 存在时取 `LastError()`；`if !due(prev, cur, lastWrite, now) { continue }`；写入时 `Heartbeat: now`、`Updated: lastChange`（内容或错误变化时更新为 now）。
- `due(prev, cur, lastWrite, now)`：`prev.Transport != cur.Transport || prev.TransportState != cur.TransportState || prev.TransportDetail != cur.TransportDetail || prev.TransportError != cur.TransportError || now.Sub(lastWrite) >= heartbeatEvery`。
- `writeState(path string, s state.State)`：填 `s.PID = os.Getpid()` 后调 `state.Write`；初始写入与轮询写入都改用它。
- 轮询器的错误文本要截断到 200 字节（`LastError` 已保证，这里不重复截断）。

- [ ] **Step 4: 运行，确认通过**

Run: `go test ./cmd/wg-user -v && go vet ./...`

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(daemon): heartbeat the state file and record the last transport error"
jj new
```

---

### Task 4: `status` 显示最后错误与心跳年龄

**Files:**
- Modify: `wg-user`（`cmd_status`）
- Test: `test/shell/cli_test.sh`

**Interfaces:**
- Consumes: `run/state` 的 `transport_error` / `heartbeat`（Task 1、Task 3）
- Produces: `status` 输出追加两行（顺序固定）：`last error: <text>`、`heartbeat: <N>s ago`
- Produces: 心跳 > 45 s（`WGU_HEARTBEAT_TIMEOUT`）时一行 `WARN`

- [ ] **Step 1: 写失败测试**

`test/shell/cli_test.sh` 在既有 status 用例旁新增（沿用 `must_contain` / `must_not_contain`）：

```sh
# 10a. 有错误 + 新鲜心跳
#      run/state 追加 transport_error=wstunnel: dial: i/o timeout、heartbeat=$(date +%s)
#      断言包含 "last error: wstunnel: dial: i/o timeout" 与 "heartbeat: "；
#      且 must_not_contain "WARN"（新鲜心跳不告警）
# 10b. 心跳陈旧（用 600s 偏移，避免与执行耗时赛跑）
#      heartbeat=$((now-600)) → 输出包含 "WARN" 与 "heartbeat is 6"（60x 的前缀，容忍 ±1s）
# 10c. 旧 state（无 heartbeat 键）
#      断言 must_not_contain "heartbeat:"，且 must_not_contain "heartbeat is"
# 10d. 时钟回拨
#      heartbeat=$((now+600)) → 输出包含 "heartbeat: 0s ago"，不出现负数
```

- [ ] **Step 2: 运行，确认失败**

Run: `sh test/shell/cli_test.sh`
Expected: FAIL（`last error:` 不存在）

- [ ] **Step 3: 实现**

`wg-user` 的 `cmd_status`，在 `transport:` 行之后：

```sh
# `set -eu` 下不能用 `cond && cmd` 作为独立语句：条件为假时整条返回 1 会直接退出。
err=$(state_value transport_error)
if [ -n "$err" ]; then
    log_info "last error: $err"
fi
hb=$(state_value heartbeat)
case "$hb" in
    ''|*[!0-9]*) : ;;                    # 键缺失或非数字：静默跳过
    *)
        now=$(date +%s); age=$((now - hb)); [ "$age" -lt 0 ] && age=0
        log_info "heartbeat: ${age}s ago"
        if [ "$age" -gt "${WGU_HEARTBEAT_TIMEOUT:-45}" ]; then
            log_warn "daemon heartbeat is ${age}s old; it may be frozen or wedged"
        fi
        ;;
esac
```

- [ ] **Step 4: 运行，确认通过**

Run: `sh test/shell/cli_test.sh && make verify`

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(cli): show the last transport error and heartbeat age in status"
jj new
```

---

### Task 5: `healthcheck` 子命令与日志轮转

**Files:**
- Modify: `wg-user`（新增 `cmd_healthcheck`、`rotate_log`；更新头部注释里的子命令列表）
- Test: `test/shell/cli_test.sh`

**Interfaces:**
- Produces: `wg-user healthcheck` → stdout 一个词 `healthy|stopped|dead|stale`；退出码 `healthy|stopped=0`，`dead|stale=1`
- Consumes: `transport_error`/`heartbeat`（Task 4 同源）、`run/stopped`（Task 6 会写它）
- Produces: 启动时若 `log/wg-user.log` > `1048576` 字节则 `mv` 为 `wg-user.log.1`

- [ ] **Step 1: 写失败测试**

`test/shell/cli_test.sh` 新增：

```sh
# 11. healthcheck 四态
#     a. 正常启动 stub daemon 且写新鲜 heartbeat → "healthy"，退出 0
#     b. 不写 pidfile（或写一个不存在的 pid）→ "dead"，退出 1
#     c. heartbeat 取 now-120 → "stale"，退出 1
#     d. 存在 run/stopped → "stopped"，退出 0（即使 pidfile 缺失）
#     e. WGU_HEARTBEAT_TIMEOUT=5 且 heartbeat=now-10 → "stale"
# 12. 日志轮转
#     写入 2 MiB 的 log/wg-user.log，cli start → log/wg-user.log.1 存在且大小 ≥ 2 MiB，
#     新 log/wg-user.log 存在且远小于 1 MiB；再次 start 不会产生 .2
```

- [ ] **Step 2: 运行，确认失败**

Run: `sh test/shell/cli_test.sh`
Expected: FAIL（`healthcheck` 被当成未知子命令，退出 2）

- [ ] **Step 3: 实现**

`wg-user`：

- 顶部注释加一行 `#   healthcheck            — healthy|stopped|dead|stale（exit 0/0/1/1）`。
- `cmd_healthcheck`：`run/stopped` 存在 → 打印 `stopped`，返回 0；`running_pid` 失败 → `dead`，返回 1；读 `heartbeat`，缺失或 `now-hb > ${WGU_HEARTBEAT_TIMEOUT:-45}` → `stale`，返回 1；否则 `healthy`，返回 0。只用 `log_info` 之外的普通 `printf`（stdout 只允许一个词），诊断信息走 `log_warn` 到 stderr。
- `rotate_log`：在 `cmd_start` 的 `nohup … > "$LOG"` 之前调用：

```sh
rotate_log() {
    # `set -eu` 下不能写 `[ -f … ] && [ … ] && mv`：条件为假会让整条返回 1。
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1048576 ]; then
        mv -f "$LOG" "$LOG.1"
    fi
}
```

- `main` 的 case 加 `healthcheck)`。

- [ ] **Step 4: 运行，确认通过**

Run: `sh test/shell/cli_test.sh && make verify`

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(cli): add healthcheck and rotate an oversized log on start"
jj new
```

---

### Task 6: watchdog 自愈 + 停止哨兵 + 启动互斥

**Files:**
- Create: `common/watchdog.sh`
- Modify: `service.sh`（替换内嵌 heredoc 为复制并启动）、`wg-user`（哨兵 + 锁）
- Test: `test/shell/watchdog_test.sh`、`test/shell/cli_test.sh`
- Modify: `Makefile`（`verify` 的测试列表加入 `watchdog_test.sh`）

**Interfaces:**
- Consumes: `wg-user healthcheck`（Task 5）的词表、`wg-user start|restart|reload`
- Produces: `run/stopped`（`stop` 写、`start` 删）、`run/lock`（目录 + `pid` 文件）
- Produces: `$ROOT/wg-user-reload` 由 `service.sh` 从 `common/watchdog.sh` 复制生成（**文件名不变**，`uninstall.sh` 与文档无需改动）

- [ ] **Step 1: 写失败测试**

`test/shell/watchdog_test.sh`（新文件，风格照 `cli_test.sh`：`set -eu`、`mktemp -d`、`trap cleanup`、`pass/fail`）：

- 假模块根：`$MOD/{common,run,etc}`，`cp common/util.sh`、`cp common/watchdog.sh "$MOD/wg-user-reload"`。
- stub `$MOD/wg-user`：`healthcheck` 打印 `$(cat "$MOD/run/fake-health")` 并按词返回 0/1；其它子命令 `printf '%s\n' "$*" >> "$MOD/run/calls"`。
- 以 `WGU_RELOAD_INTERVAL=1 WGU_BACKOFF_MAX=2` 后台启动 watchdog，`sleep` 若干秒后 `kill`。
- 用例：
  - a. `fake-health=healthy` → `run/calls` 为空
  - b. `fake-health=dead` → 出现 `start`
  - c. `fake-health=stale` → 出现 `restart`
  - d. `fake-health=dead` + `touch run/stopped` → `run/calls` 为空，且日志含 `stopped`
  - e. `fake-health=healthy` + 修改 `etc/wireproxy.conf` → 出现 `reload`
  - f. `fake-health=dead` 持续 5 tick、`WGU_BACKOFF_MAX=2` → `start` 次数 ≤ 3（证明退避生效，不是每 tick 一次）

`test/shell/cli_test.sh` 新增：

- g. 并发互斥：两个 `cli start` 同时后台执行，结束后 `run/wg-user.pid` 只有一个存活进程、`run/lock` 已释放；
- h. 哨兵：`cli stop` 后 `run/stopped` 存在；`cli start` 后不存在。

- [ ] **Step 2: 运行，确认失败**

Run: `sh test/shell/cli_test.sh; sh test/shell/watchdog_test.sh`
Expected: FAIL（`common/watchdog.sh` 不存在；`run/stopped`/`run/lock` 未实现）

- [ ] **Step 3: 实现**

`common/watchdog.sh`：

```sh
#!/system/bin/sh
# wg-user-reload — supervises the daemon: applies config edits and restarts it
# when it stops answering. service.sh copies this file to $ROOT/wg-user-reload.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$ROOT/common/util.sh"
CONF="$ROOT/etc/wireproxy.conf"
INTERVAL="${WGU_RELOAD_INTERVAL:-5}"
BACKOFF_MAX="${WGU_BACKOFF_MAX:-60}"
```

逻辑：`sig()` 沿用 cksum；循环先处理配置变化（`health == stopped` 时只记一行，否则 `reload` 并 `continue`），再按 `healthcheck` 的词分派；失败计数 `n` 决定下次允许尝试的时间 `now + min(INTERVAL * 2^n, BACKOFF_MAX)`；只在状态词变化或动作发生时 `log_info`/`log_warn`。

`service.sh`：删掉 heredoc，改成

```sh
cp -f "$ROOT/common/watchdog.sh" "$ROOT/wg-user-reload"
chmod 0755 "$ROOT/wg-user-reload"
nohup "$ROOT/wg-user-reload" > "$ROOT/log/watcher.log" 2>&1 &
```

（保留 `watcher.pid` 的写入与 `log_info "watcher started"`。）

`wg-user`：

- `cmd_stop` 成功路径写 `"$(date +%s)\n" > "$ROOT/run/stopped"`；
- `cmd_start` 开头 `rm -f "$ROOT/run/stopped"`；
- `cmd_start`/`cmd_stop` 用 `lock_acquire`/`lock_release`（`mkdir "$ROOT/run/lock"` + 写 `$$`，50 × `sleep 0.1`，陈旧锁按 `$LOCK/pid` 判活后删除，超时返回 1）。

`Makefile`：`verify` 的循环改成 `for t in test/shell/cli_test.sh test/shell/install_test.sh test/shell/watchdog_test.sh; do …`。

- [ ] **Step 4: 运行，确认通过**

Run: `sh test/shell/watchdog_test.sh && sh test/shell/cli_test.sh && sh test/shell/install_test.sh && make verify`
Expected: 全部 PASS

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(service): self-healing watchdog, stop sentinel and start lock"
jj new
```

---

### Task 7: WebUI 显示最后错误与心跳停滞

**Files:**
- Modify: `webui/src/App.tsx`、`webui/src/i18n/en.ts`、`webui/src/i18n/zh.ts`、`webui/test/smoke.mjs`
- Rebuild + commit: `webroot/app.js`、`webroot/index.html`、`webroot/style.css`（`make webui`）

**Interfaces:**
- Consumes: `wg-user status` 的 `last error:` / `heartbeat: <N>s ago` 两行（Task 4）
- Produces: `transport.lastError`、`transport.stale` 两个 i18n 键；`parseLastError(lines): string`、`parseHeartbeatAge(lines): number | null`

- [ ] **Step 1: 写失败测试**

`webui/test/smoke.mjs`：

- 新增 fixture：`STATUS_STALE = [RUNNING, transport(connected), 'last error: wstunnel: dial: i/o timeout', 'heartbeat: 47s ago']`。
- 断言渲染结果同时包含 `i/o timeout` 与 `No heartbeat for 47s`（zh 语言下断言中文串 `47s 无心跳`）。

- [ ] **Step 2: 运行，确认失败**

Run: `pnpm --dir webui run check`
Expected: FAIL（断言找不到文本）

- [ ] **Step 3: 实现**

- `App.tsx`：`parseLastError` 取第一个 `/^last error:\s*(.*)$/` 的捕获；`parseHeartbeatAge` 取 `/^heartbeat:\s*(\d+)s ago$/`；把这两类行加入 `meta` 的排除正则（`^(?:last log:|transport:|last error:|heartbeat:)`）。
- Transport 行下方：`lastError` 非空 → `<div class="text-rose-400 text-xs mt-1 break-all">{t('transport.lastError', { msg: lastError })}</div>`；`age > 45`（与 `WGU_HEARTBEAT_TIMEOUT` 的默认值一致）→ 同色 `{t('transport.stale', { secs: age })}`。
- i18n：`'transport.lastError': 'Last error: {msg}'` / `'最近错误：{msg}'`；`'transport.stale': 'No heartbeat for {secs}s — the daemon may be frozen'` / `'{secs}s 无心跳，进程可能已被冻结'`。
- `make webui` 重新生成 `webroot/`。

- [ ] **Step 4: 运行，确认通过**

Run: `pnpm --dir webui run check && make webui && git status --short webroot/`
Expected: PASS；`webroot/` 有且只有预期的三处改动

- [ ] **Step 5: 提交**

```bash
jj describe -m "feat(webui): surface the last transport error and a stale heartbeat"
jj new
```

---

### Task 8: CI 与工具链一致（`-race` + 钉版本）

**Files:**
- Create: `.go-version`
- Modify: `Makefile`（`test-race` 目标、`verify` 的版本一致性检查）、`.github/workflows/ci.yml`、`.github/workflows/release.yml`

**Interfaces:**
- Produces: `make test-race`（`go test -race ./...`）
- Produces: `.go-version`（内容 `1.26.5`），两个 workflow 用 `go-version-file: .go-version`

- [ ] **Step 1: 先加检查，让它失败**

`Makefile` 的 `verify` 末尾加一段：读取 `.tool-versions` 里 `golang ` 的值与 `.go-version` 比较，不一致或缺失则报错退出 1。

Run: `make verify`
Expected: FAIL（`.go-version` 不存在）

- [ ] **Step 2: 创建 `.go-version`**

内容 `1.26.5`（与 `.tool-versions` 的 `golang 1.26.5` 一致）。

Run: `make verify`
Expected: PASS

- [ ] **Step 3: 加 `test-race` 并接入 CI**

- `Makefile`：`test-race:` 目标，命令 `go test -race ./...`。
- `ci.yml`：`setup-go` 换成 `with: { go-version-file: .go-version }`；在 `go vet + go test` 之后加一步 `- name: go test -race` / `run: make test-race`。
- `release.yml`：同样换成 `go-version-file: .go-version`（release 不需要 race）。

- [ ] **Step 4: 运行，确认通过**

Run: `make test-race && make verify`
Expected: PASS。若本机缺少 gcc（`-race` 需要 cgo），安装后重跑；CI 的 ubuntu runner 自带。

- [ ] **Step 5: 提交**

```bash
jj describe -m "ci: pin the Go toolchain and run the test suite with -race"
jj new
```

---

### Task 9: 0.3.3 发布准备（版本、文档、打包、真机验收）

**Files:**
- Modify: `module.prop`、`webui/package.json`、`docs/CHANGELOG.md`、`docs/ARCHITECTURE.md`、`docs/TUNNEL-SERVER.md`、`README.md`

**Interfaces:**
- Consumes: 前面所有任务的行为
- Produces: `0.3.3` / versionCode `9`；文档与新行为一致

- [ ] **Step 1: 版本与 CHANGELOG**

- `module.prop`：`version=0.3.3`、`versionCode=9`；`webui/package.json`：`0.3.3`。
- `docs/CHANGELOG.md` 新增 `## [0.3.3] — 2026-12-02`：心跳与最后错误、`status` 新行、`healthcheck`、watchdog 自愈与停止哨兵、日志降噪与轮转、CI race/版本钉死。每条写给"遇到问题的人"看，不是 commit 复述。

- [ ] **Step 2: 文档同步**

- `docs/ARCHITECTURE.md` §6：运行时模型加"心跳/错误写入"一项；§7.3 状态文件契约改成七行并解释 `updated` 与 `heartbeat` 的区别；CLI 表加 `healthcheck`，`start`/`stop` 行补哨兵与锁。
- `docs/TUNNEL-SERVER.md` §8：把"transport 卡在 connecting"的排查顺序改成先看 `status` 的 `last error`/`heartbeat`，再按既有条目往下查。
- `README.md`：CLI 表加 `healthcheck`；CI 表把 `build-go` 的说明补上 `-race`；发布相关不动。

- [ ] **Step 3: 本地全量验证**

```bash
make test && make test-race && make verify
pnpm --dir webui run check
make clean && make package
```

Expected: 全绿；`archive check: all 14 required entries present`；zip 大小记录在案。

- [ ] **Step 4: 真机验收（按 CONTRIBUTING 的第 1 条）**

在手机上（`~/wg-sync/bin/wgphone` 通道）：

1. 安装新包并 `wg-user restart`；
2. `wgphone status` → 有 `heartbeat: Ns ago`；`cgroup: /`；
3. `kill -STOP <pid>`，等 ~50 s，`status` 出现 WARN，随后 watchdog 把 daemon 换掉（`pid` 变化、心跳恢复）；
4. `wg-user stop` → `run/stopped` 存在；等 3 个 tick 确认 watchdog 没有拉起；
5. `wg-user start` → 哨兵消失、连接恢复；改一次配置确认仍会 reload；
6. `curl --socks5 127.0.0.1:1080 --http0.9 http://10.66.0.1:22/` → `SSH-2.0-OpenSSH_9.9`。

- [ ] **Step 5: 提交 + PR**

```bash
jj describe -m "release: 0.3.3"
jj new
```

按 `CONTRIBUTING.md`：开 PR（不改 job 名）、等三项检查绿、合并、把 tag 打在合并提交上并立即推送、核对 release 资产（`sha256sum -c SHA256SUMS`、zip 内 `module.prop`、每 ABI 一个二进制）。

---

## 自检记录

- **Spec 覆盖**：4.1→Task 1；4.2→Task 2；4.3→Task 4；4.4→Task 5；4.5/4.6→Task 6；4.7→Task 3（过滤）+ Task 5（轮转）；4.8→Task 8；4.9→Task 7；验收→Task 9。
- **Review Focus 落点**：1→Task 4 用例 10c、Task 5 用例 e；2→Task 6 用例 d；3→Task 6 用例 g；4→Task 3 `TestDue`/`TestRealMain_WritesHeartbeatWhileIdle`；5→Task 3 `TestChatterFilter`。
- **命名一致**：`transport_error`/`heartbeat`（键）、`TransportError`/`Heartbeat`（Go）、`healthy|stopped|dead|stale`（词表）、`run/stopped`（哨兵）、`run/lock`（锁）、`wg-user-reload`（生成脚本名，不变）。
