# DialogGuard.spoon

[中文](#zh) | [English](#en)

**A Hammerspoon Spoon that denies/cancels unanswered macOS system dialogs so blocked unattended tasks can fail fast instead of hanging forever.**

> Version 1.0.0 · Author lihuu · License MIT · Requires Hammerspoon on macOS

It does **not** bypass TCC/Gatekeeper, does **not** elevate privileges, does **not** modify the TCC database, and **never** clicks "Allow", "Open", "Open Anyway", or "Move to Trash".

<a id="zh"></a>
## 中文

**DialogGuard 是一个 Hammerspoon Spoon：当 macOS 的 TCC 权限弹窗或 Gatekeeper 确认弹窗长时间无人处理时，自动点击「拒绝 / 取消」，让被阻塞的任务尽快失败或继续，而不是无限期等人工确认。**

它**不绕过 TCC / Gatekeeper、不提权、不改 TCC 数据库**，也**绝不**点「允许 / 打开 / 仍要打开 / 移到废纸篓」。

### 处理范围（真机实测，macOS 27.2 / Apple Silicon）

| 弹窗 | 动作 |
|---|---|
| TCC 私有目录访问（Documents / Desktop / Downloads） | 点 `Don’t Allow`（拒绝） |
| Gatekeeper「已损坏」 | 点 `Cancel` |
| Gatekeeper「未验证 / Not Opened」 | 点 `Done`（该变体没有 Cancel） |
| Gatekeeper「从互联网下载，确定要打开吗」 | 点 `Cancel`，**绝不点 `Open`** |

普通应用弹窗、文件选择框、密码框、通知、菜单栏组件一律不处理（判不出就跳过）。默认等 **15 秒**无人处理才动手；点击前会重新抓快照复核（内容变了就放弃），点击后 1 秒重抓，**确认弹窗消失才记 `result_success`**，否则记 `result_unknown`。

### 安装

方式一：git clone（推荐）

```bash
git clone https://github.com/lihuu/DialogGuard.spoon.git \
  ~/.hammerspoon/Spoons/DialogGuard.spoon
```

方式二：下载 Release zip

从 [Releases](https://github.com/lihuu/DialogGuard.spoon/releases) 下载 `DialogGuard.spoon-1.0.0.zip`，解压后把 `DialogGuard.spoon` 整个目录放进 `~/.hammerspoon/Spoons/`：

```bash
unzip DialogGuard.spoon-1.0.0.zip -d /tmp
mv /tmp/DialogGuard.spoon ~/.hammerspoon/Spoons/
```

方式三：手工复制已有目录（例如从 dotfiles 或 U 盘）

```bash
cp -R /path/to/DialogGuard.spoon ~/.hammerspoon/Spoons/
```

确认安装：

```bash
ls ~/.hammerspoon/Spoons/DialogGuard.spoon/init.lua
```

### 使用

系统设置 → 隐私与安全性 → **辅助功能** 勾选 Hammerspoon（可用 `hs.accessibilityState()` 确认），然后在 `~/.hammerspoon/init.lua` 中：

```lua
hs.loadSpoon("DialogGuard")
spoon.DialogGuard:start({
	enabled = true,   -- 总开关
	timeout = 15,     -- 等多少秒无人处理就拒绝/取消
	debug = false,    -- true 输出排查日志
})
```

菜单栏 **Hammerspoon → Reload Config** 生效。`start()` 是幂等的（重复调用返回同一实例）。

### 配置

所有字段都有默认值，只需写想改的：

| 字段 | 默认 | 说明 |
|---|---|---|
| `enabled` | `true` | 总开关；`false` 不安装监听 |
| `timeout` | `15` | 检测到目标弹窗后等待秒数（`< 0` 按 0 处理） |
| `debug` | `false` | 输出 debug 级日志（默认不落盘） |
| `dryRun` | `false` | 只记录将点击的按钮，不真点（仍走验证，通常最终 `result_unknown`） |
| `verifyDelay` | `1.0` | 点击后等多久做第一次验证（秒） |
| `verifyAttempts` | `2` | 验证最多抓取几次（`< 1` 按 1 处理） |
| `sweepInterval` | `5.0` | 低频兜底补扫间隔（秒），`<= 0` 关闭 |
| `logFile` | `~/Library/Logs/DialogGuard.log` | 文件日志；`false` 关闭（仍输出到 Console） |

把 `timeout` 调小会更快释放被阻塞的任务，但用户“正好在点”的窗口更容易被抢先处理；15 秒是留给人工反应的默认余量。

### 诊断

Hammerspoon Console：

```lua
dialogguard.probe:dump()    -- 当前弹窗的 AX 信息 + 分类 + 拟执行动作（只读）
dialogguard.probe:windows() -- 所有窗口，弹窗打 *
dialogguard.probe:tree()    -- 弹窗 AX 元素树
dialogguard.probe:status()  -- 累计计数 / 待处理计时器 / 最近日志
dialogguard.status()        -- 配置摘要 + 上述状态
dialogguard.stop()          -- 手动停止（Reload Config 后恢复）
spoon.DialogGuard:isRunning()
```

日志：`~/Library/Logs/DialogGuard.log`。只有确认弹窗消失才记 `result_success`；无法确认记 `result_unknown`。不要把 `action` 当成成功。

### 运行限制

- 需要 Hammerspoon 运行在**已登录的图形会话**中，并授予「辅助功能」权限；Hammerspoon 崩溃或未运行时没有任何保护。
- 锁屏 / 登录窗口 / 快速用户切换期间不可靠（未实测）；注销后 Spoon 随会话停止。
- 判定依赖系统文案与按钮名，macOS 更新文案会漏处理（宁可漏，不误点）。
- 不处理普通应用弹窗、文件选择框、密码框、通知横幅；只保证「拒绝 / 取消」，不保证请求方优雅失败或重试。
- 不能替代 MDM / PPPC 配置。

完整原理、能力矩阵、未验证项与真机复现步骤见 [docs/dialog-guard.md](docs/dialog-guard.md)（[English](docs/dialog-guard.en.md)）。

### 测试

纯 Lua 单测，不需要 Hammerspoon（Lua 5.4+）：

```bash
cd ~/.hammerspoon/Spoons/DialogGuard.spoon
lua tests/run.lua        # 退出码 0=通过
./tests/run-tests.sh     # 打印 Lua 版本并透传退出码
```

当前 **103 条用例全过**。

### License

MIT，见 [LICENSE](LICENSE)。

---

<a id="en"></a>
## English

**DialogGuard is a Hammerspoon Spoon: when a macOS TCC permission prompt or a Gatekeeper confirmation dialog sits unanswered, it clicks "Deny / Cancel" after a timeout so blocked tasks can fail fast or continue.**

It does **not** bypass TCC/Gatekeeper, does **not** elevate privileges, does **not** modify the TCC database, and **never** clicks "Allow", "Open", "Open Anyway", or "Move to Trash".

### Scope (verified on real hardware, macOS 27.2 / Apple Silicon)

| Dialog | Action |
|---|---|
| TCC protected-folder access (Documents / Desktop / Downloads) | Clicks `Don’t Allow` |
| Gatekeeper "is damaged" | Clicks `Cancel` |
| Gatekeeper "Not Opened" | Clicks `Done` (this variant has no Cancel) |
| Gatekeeper "downloaded from the Internet, open?" confirmation | Clicks `Cancel`; **never** clicks `Open` |

Ordinary app dialogs, file pickers, password prompts, notifications, and menu-bar widgets are never touched (anything unrecognized is skipped). By default it waits **15 seconds** before acting. It re-captures the dialog before clicking (and aborts if the content changed), then re-captures about 1 second after clicking; it records `result_success` only when the dialog is confirmed gone, otherwise `result_unknown`.

### Installation

Option 1: git clone (recommended)

```bash
git clone https://github.com/lihuu/DialogGuard.spoon.git \
  ~/.hammerspoon/Spoons/DialogGuard.spoon
```

Option 2: Release zip

Download `DialogGuard.spoon-1.0.0.zip` from [Releases](https://github.com/lihuu/DialogGuard.spoon/releases), then move the extracted `DialogGuard.spoon` directory into `~/.hammerspoon/Spoons/`:

```bash
unzip DialogGuard.spoon-1.0.0.zip -d /tmp
mv /tmp/DialogGuard.spoon ~/.hammerspoon/Spoons/
```

Option 3: manual copy (from dotfiles, a USB drive, etc.)

```bash
cp -R /path/to/DialogGuard.spoon ~/.hammerspoon/Spoons/
```

Verify the install:

```bash
ls ~/.hammerspoon/Spoons/DialogGuard.spoon/init.lua
```

### Usage

Grant Hammerspoon **Accessibility** permission (System Settings → Privacy & Security → Accessibility; check with `hs.accessibilityState()`), then add this to `~/.hammerspoon/init.lua`:

```lua
hs.loadSpoon("DialogGuard")
spoon.DialogGuard:start({
	enabled = true,   -- master switch
	timeout = 15,     -- seconds to wait before denying/cancelling
	debug = false,    -- true enables debug logging
})
```

Then choose **Hammerspoon → Reload Config**. `start()` is idempotent (repeated calls return the same instance).

### Configuration

Every field has a default; only override what you need.

| Field | Default | Description |
|---|---|---|
| `enabled` | `true` | Master switch; `false` installs no watchers |
| `timeout` | `15` | Seconds to wait after detecting a target dialog (`< 0` → 0) |
| `debug` | `false` | Debug-level logging (not written to the log file by default) |
| `dryRun` | `false` | Log the button that would be clicked; do not click (still runs verification, so it usually ends with `result_unknown`) |
| `verifyDelay` | `1.0` | Delay before the first post-click verification (seconds) |
| `verifyAttempts` | `2` | Maximum verification capture attempts (`< 1` → 1) |
| `sweepInterval` | `5.0` | Low-frequency fallback sweep interval (seconds); `<= 0` disables |
| `logFile` | `~/Library/Logs/DialogGuard.log` | File log; `false` disables it (Console output remains) |

Lowering `timeout` frees blocked tasks sooner, but makes it more likely to act while a user is about to click; 15 seconds is the default margin for human reaction.

### Diagnostics

In the Hammerspoon Console:

```lua
dialogguard.probe:dump()    -- snapshot + classification + planned action (read-only)
dialogguard.probe:windows() -- all windows, dialogs marked with *
dialogguard.probe:tree()    -- AX element tree of dialogs
dialogguard.probe:status()  -- counters / pending timers / recent log lines
dialogguard.status()        -- config summary + the above
dialogguard.stop()          -- stop now (comes back after Reload Config)
spoon.DialogGuard:isRunning()
```

Log: `~/Library/Logs/DialogGuard.log`. `result_success` is written only after the dialog is confirmed gone; otherwise `result_unknown`. Do not treat `action` as success.

### Limitations

- Hammerspoon must run inside a **logged-in graphical session** with Accessibility permission; there is no protection while Hammerspoon is not running.
- Unreliable while the screen is locked / at the login window / during fast user switching (not tested); the Spoon stops when the user logs out.
- Detection depends on system wording and button titles; macOS updates can cause missed dialogs (skipping is intentional: never misclick).
- Ordinary app dialogs, file pickers, password prompts, and notification banners are not handled. Only "deny / cancel" is guaranteed; whether the requester fails gracefully or retries is up to it.
- Not a replacement for MDM / PPPC configuration.

Full rationale, capability matrix, unverified items, and real-hardware reproduction steps: [docs/dialog-guard.en.md](docs/dialog-guard.en.md) ([中文](docs/dialog-guard.md)).

### Tests

Pure-Lua unit tests, no Hammerspoon required (Lua 5.4+):

```bash
cd ~/.hammerspoon/Spoons/DialogGuard.spoon
lua tests/run.lua        # exit code 0 = pass
./tests/run-tests.sh     # prints Lua version, forwards exit code
```

Currently **103 tests, all passing**.

### License

MIT — see [LICENSE](LICENSE).
