# DialogGuard：无人值守弹窗超时拒绝 — 可行性验证与设计结论

English: [dialog-guard.en.md](dialog-guard.en.md)

> 状态：第一阶段（TCC 权限弹窗）与第二阶段（Gatekeeper：运行确认 + 互联网下载确认）已落地，并在真机完成端到端实测
> 版本：1.0.0（作者 lihuu，MIT）
> 代码：`init.lua`（Spoon 入口）+ `lib/dialogguard/`（9 个模块）+ `tests/`（纯 Lua 单测）
> 入口：在你的 `~/.hammerspoon/init.lua` 中 `hs.loadSpoon("DialogGuard")` + `spoon.DialogGuard:start({...})`
> 实测环境：MacBook Pro（Apple Silicon）/ macOS 27.2 (26B118) / Hammerspoon 1.1.1 / 系统主语言 en-US
> 实测日期：2026-10-22（实验用一次性探针 app，未入库）

---

## 1. 结论

**Hammerspoon 能在无人值守时可靠接管三类系统弹窗：TCC 文件访问确认、Gatekeeper 运行确认（已损坏 / 未验证）、Gatekeeper 互联网下载确认（“确定要打开吗”）。**
默认等待 **15 秒**无人处理后，点击弹窗里“最安全”的拒绝/取消按钮，并在点击后重新抓取窗口，**确认弹窗真的消失才算成功**。

它解决的是“后台任务被一个没人点的弹窗无限期挂住”，不是“绕过系统安全机制”。

| 目标 | 非目标 |
|------|--------|
| 无人值守时弹窗不再无限期阻塞 | 不绕过 TCC / Gatekeeper，不提权，不关 SIP，不改 TCC 数据库 |
| 只点「拒绝 / 取消」类按钮 | **永不**点「允许 / 打开 / 仍要打开 / 移到废纸篓」 |
| 点击前复核、点击后验证 | 不保证请求方能正确失败或自动重试 |
| 留结构化日志供复盘 | 不处理普通应用弹窗、文件选择框、密码框、通知横幅 |

能力速览（细节见 §2）：

| 弹窗 | 是否处理 | 动作 |
|------|----------|------|
| TCC 文件访问（Documents / Desktop / Downloads） | ✅ 已实测 | 点 `Don’t Allow`（拒绝） |
| Gatekeeper「已损坏」变体 | ✅ 已实测 | 点 `Cancel` |
| Gatekeeper「未验证 / Not Opened」变体 | ✅ 已实测（该变体按钮为 `Done`） | 点 `Done`（无 Cancel） |
| Gatekeeper 互联网下载确认（“确定要打开吗”） | ✅ 已实测 | 点 `Cancel`（**绝不点 `Open`**） |
| 其它 TCC（麦克风 / 相机 / 屏幕录制 / 本地网络 / 蓝牙等） | ⚠️ 文案命中时按 `tcc` 处理，未逐项实测 | 点拒绝类按钮 |
| Automation（AppleEvents）TCC | ❓ 未验证（测试 app 被静默拒绝，没出现弹窗） | — |
| 普通应用弹窗 / 通知 / 文件选择框 / 密码框 | ❌ 不处理 | 跳过（debug `skip`） |

---

## 2. 第一阶段：可行性验证结论（重点）

### 2.1 能力矩阵

| 弹窗类型 | 能否发现 | AX 可读 | 按钮定位 | 点击与结果 |
|----------|----------|---------|----------|------------|
| **TCC 文件访问**<br>（Documents / Desktop / Downloads 均验证） | ✅ `hs.window.filter` 的 `windowCreated` 触发（appName = `UserNotificationCenter`） | ✅ `role=AXWindow`、`subrole=AXSystemDialog`、`desc="alert"`；正文在 `AXStaticText` 的 `AXValue` | ✅ `Don’t Allow`（U+2019 弯引号，identifier `action-button-2`）、`Allow`（`action-button-1`）、`Help` | ✅ `AXPress` 后约 1.5s 内窗口消失；请求进程的 `opendir` 返回 NULL、`errno=1`(EPERM) 后继续执行 → **拒绝真的生效** |
| **Gatekeeper「已损坏」**<br>（ad-hoc 签名 + quarantine） | ⚠️ **`hs.window.filter` 看不到**；`hs.window.allWindows()` / `app:allWindows()` 里有；对 `CoreServicesUIAgent` 建 AX observer 后 `AXWindowCreated` / `AXFocusedWindowChanged` 触发 | ✅ 同上：`subrole=AXSystemDialog`、`desc="alert"`，正文含 `… is damaged and can’t be opened. You should move it to the Trash.` | ✅ `Move to Trash`（`action-button--992`）、`Cancel`（`action-button--998`）、`Help` | ✅ `AXPress` `Cancel` 后窗口消失，被拦截的进程未启动 |
| **Gatekeeper「未验证 / Not Opened」**<br>（无签名 x86_64 + quarantine） | ✅ 同宿主 `CoreServicesUIAgent`；实测经 `allWindows` / AX 读取到（该变体的 observer 事件未单独记录） | ✅ 正文 `“GKX86” Not Opened` + `Apple could not verify … is free of malware …` | ✅ `Move to Trash`、`Done`（`action-button--997`）、`Help`；**没有 `Cancel`** | ✅ 安全出口是 `Done`；`AXPress` `Done` 后 2s 内 `result_success`，窗口消失、被拦截进程未启动，`Move to Trash` 未被触碰 |
| **Gatekeeper 互联网下载确认**<br>（已公证第三方 app + ditto 到新路径 + quarantine） | ⚠️ 同宿主 `CoreServicesUIAgent`；沿用 AX observer / `allWindows()` 发现路径（未单独验证 filter 是否可见） | ✅ `subrole=AXSystemDialog`、`desc="alert"`；正文含 `… is an app downloaded from the Internet. Are you sure you want to open it?` 与 `Apple checked it for malicious software and none was detected.` | ✅ `Cancel`（`action-button--998`）、`Open`（`action-button--997`）、`Help` | ✅ `AXPress` `Cancel` 后窗口消失，测试 app 进程未启动（`Open` 未被点）；timeout=5 测试实例下 `detected` → `action` → 1s 后 `result_success`（attempts=1） |

两点直接结论：

1. **只靠 `hs.window.filter` 会漏掉 Gatekeeper。** TCC 弹窗能被 filter 捕获，Gatekeeper 弹窗不在 `hs.window.visibleWindows()` 里，filter 的 `getWindows()` 也不含它，因此不会有 `windowCreated` 事件，必须补 AX observer。
2. **`performAction("AXPress")` 的返回值不能当成功依据。** 实测成功时返回值常常是一个随即失效的元素（`*element invalid*`），所以是否真的关闭一律由点击后重新抓取确认。

### 2.2 未验证 / 无法验证的项（不要当成已支持）

| 项 | 实际情况 |
|----|----------|
| **Automation（AppleEvents）TCC 弹窗** | ad-hoc 测试 app 向 Finder 发 AppleEvent，系统**没有弹窗**，直接返回 `-1743`（`Not authorized to send Apple events to Finder.`）。该类型是否有可见弹窗、能否 AX 操作，均未验证 |
| **中文界面文案** | 未实测（测试机主语言 en-US）。代码按中英双语短语写，需要在中文系统上复核 |
| **锁屏 / 登录窗口 / 快速用户切换** | 未实测（避免把正在使用的机器锁住）。已知 Hammerspoon 只在已登录图形会话内运行，锁屏期间 AX 查询与弹窗显示都不可靠 |
| **点「允许 / 打开」** | 按设计永不点击，也不需要验证 |
| **其它 macOS 版本** | 只在 macOS 27.2 验证。系统文案/按钮名随版本变化，分类短语需要跟着维护 |

### 2.3 负样本（不该动的弹窗）

以下窗口在实测中全部被判为 `app_dialog` / `not_dialog`，**不建计时器、不点击**（debug 日志 `skip`）：

- MenuBarAgent 的 4 个 `AXDialog`（菜单栏小组件）
- ChatGPT 的 `AXDialog`、Cua Driver 的 `AXDialog`
- Notification Center 的 `AXSystemDialog`（Bedtime Reminder 通知内容）
- 所有普通窗口（`AXStandardWindow`）

这说明“按 owner + 文案双条件 + 按钮白名单”的保守判定，在常见干扰窗口上没有误报。

---

## 3. 架构与工作流程

### 3.1 流程

```text
窗口创建事件 / AX 通知 / 5s 低频补扫
        │
        ▼
   watcher（发现）──► ax.snapshot（压成纯 Lua 表；非弹窗直接丢弃）
        │
        ▼
   classify（kind + evidence）
        │
        ├── not_dialog / app_dialog ──────────────► skip（不建计时器，同 key 记一次）
        │
        ▼ tcc_file_access / tcc / gatekeeper
   policy.decide（deny / cancel / none）
        │
        ├── none（没有安全按钮 / 按钮歧义）───────► skip
        │
        ▼
   manager 建计时器（timeout=15s；同 key 去重）
        │
        ├── 用户先自己处理 ──────────────────────► closed_pending（取消计时，不点击）
        │
        ▼ 到点
   ax.capture 重新抓快照
        ├── 窗口没了 ───────────────────────────► closed_before_timeout
        ├── fingerprint 变了 ────────────────────► aborted_changed
        ├── 重新 classify/decide 与检测时不一致 ─► aborted_policy_changed
        │
        ▼ 三项都通过
   AXPress（原始标题 + 唯一 + enabled）
        ├── 失败 ───────────────────────────────► press_failed
        ▼
   verify：1.0s 后重抓，最多 2 次
        ├── 窗口消失 ───────────────────────────► result_success
        └── 仍在 ───────────────────────────────► result_unknown
```

### 3.2 模块职责

| 模块 | 职责 |
|------|------|
| `init.lua`（Spoon 入口） | 声明 name / version / author / homepage / license；把 `lib/` 加入 `package.path`；`start` / `stop` / `status` / `isRunning` 包装 |
| `lib/dialogguard/init.lua` | 装配 config / log / manager / watcher / probe，启动/停止，暴露 `_G.dialogguard` |
| `lib/dialogguard/config.lua` | 默认配置 + 浅合并（`nil` 不覆盖默认值）；纯数据，不碰 `hs.*` |
| `lib/dialogguard/ax.lua` | AX 适配层：窗口 → `snapshot`、按**精确标题**点按钮、计算指纹；只读 `AXStaticText`，跳过输入框值 |
| `lib/dialogguard/watcher.lua` | 三层发现机制 + 关闭事件，把窗口交给 manager |
| `lib/dialogguard/classify.lua` | `snapshot` → `kind` + `evidence`（纯函数，可单测） |
| `lib/dialogguard/policy.lua` | `kind` + 按钮列表 → `action` / `buttonTitle`（纯函数，白名单） |
| `lib/dialogguard/manager.lua` | 状态机：计时、到点复核、点击、验证、去重（纯逻辑，依赖注入） |
| `lib/dialogguard/log.lua` | 一行式结构化日志 + 200 条内存环形缓冲 + 可选文件追加 |
| `lib/dialogguard/probe.lua` | Console 只读诊断（不点任何按钮） |
| `tests/` | 纯 Lua 单测（假时钟 + 桩依赖，不启动 Hammerspoon） |

启动是幂等的（重复 `start()` 返回同一实例）；`stop()` 会停掉 watcher 和所有计时器。

---

## 4. 三层发现机制（为什么 filter 不够）

| 层 | 机制 | 覆盖对象 | 说明 |
|----|------|----------|------|
| 1 | `hs.window.filter`（`windowCreated` / `windowDestroyed`） | 普通 App 对话框、TCC 弹窗 | 观察者在 `visible = true` 上过滤，只对“可见窗口”生效 |
| 2 | `hs.axuielement.observer`（系统 agent 的 `AXWindowCreated` / `AXFocusedWindowChanged`） | **Gatekeeper 弹窗** | 这是抓到 Gatekeeper 的关键；agent 启动时由 `hs.application.watcher` 补挂，退出时解绑 |
| 3 | `hs.timer` 低频补扫（默认 5s） | 兜底 | 补观察者漏掉的事件、Hammerspoon 启动/热重载前就已存在的弹窗，并负责“窗口已消失 → `close(key)`” |

关于“为什么不能只靠 filter”的真机证据：

- TCC 弹窗：filter 的 `windowCreated` 能触发（appName = `UserNotificationCenter`），`hs.application.watcher` 也能看到该 agent 启动。
- Gatekeeper 弹窗：出现在 `hs.window.allWindows()` / `app:allWindows()` 里，但**不在** `hs.window.visibleWindows()` 里，`filter:getWindows()` 也不含 → filter 不发事件，纯 filter 方案会彻底漏掉。

纳入观察名单的宿主进程（按进程名与 bundle id 双匹配，因为部分系统 agent 没有可读 bundle id）：

| 进程 | bundle id | 本阶段结论 |
|------|-----------|------------|
| `UserNotificationCenter` | `com.apple.usernotificationcenter` | TCC 权限弹窗宿主，已实测 |
| `CoreServicesUIAgent` | `com.apple.coreservices.uiagent` | Gatekeeper 弹窗宿主，已实测 |
| `tccd` | `com.apple.tccd` | 纳入观察名单；本阶段未捕获到窗口 |
| `SecurityAgent` | `com.apple.securityagent` / `com.apple.securityagent.notification` | 纳入观察名单；本阶段未捕获到窗口 |

---

## 5. 判定与安全规则

### 5.1 分类（classify）

分类只看窗口 `subrole`、宿主（appName / bundleID）与文本短语，**不看按钮文本**。文本会先归一化：转小写、各种弯引号（`’‘“”` 等）转 ASCII 引号、压缩空白。因此真实按钮里的 `Don’t Allow`（U+2019）与 ASCII 的 `Don't Allow` 都能落到 `don't allow`。

| kind | 判定条件 | 后续 |
|------|----------|------|
| `not_dialog` | `subrole` 不属于 `AXDialog` / `AXSystemDialog` / `AXSheet`（含 nil、`AXStandardWindow`） | 跳过 |
| `gatekeeper` | 是弹窗，**且宿主是 `CoreServicesUIAgent`，且文本命中 Gatekeeper 短语**（两个条件缺一不可） | 取消 / Done |
| `tcc` | 是弹窗，**宿主是 TCC 相关进程或文本命中权限短语**（满足其一即可） | 拒绝 |
| `tcc_file_access` | 在上面 `tcc` 的基础上，文本含目录关键字（`files in your` / `folder` / 桌面 / 文稿 / 下载） | 拒绝 |
| `app_dialog` | 是弹窗，但没命中任何目标短语 | 跳过（默认不处理） |

判定依赖的短语（归一化后子串匹配，中英双语并存）：

- Gatekeeper：`cannot be opened because the developer cannot be verified`、`is damaged and can't be opened`、`apple cannot check it for malicious software`、`are you sure you want to open it`、`are you sure you want to run it`、`could not verify`、`cannot be verified`、`is free of malware`、`not opened`、`unidentified developer`、`确定要打开它吗`、`确定要运行它吗`、`无法打开`、`身份不明的开发者`、`已损坏`、`无法验证`、`无法检查`、`未打开`。
- TCC：`would like to access data from other apps`、`would like to access`、`wants to access`、`would like to control`、`would like to record`（屏幕录制）、`would like to find and connect`（本地网络）、`would like to use bluetooth`（蓝牙）、`想要访问`、`想访问`、`想要控制`、`想要使用`、`想要录制`、`想要查找并连接`、`想要使用蓝牙`。

其中 `are you sure you want to open it` / `are you sure you want to run it`（中文 `确定要打开它吗` / `确定要运行它吗`）覆盖“从互联网下载，确定要打开/运行吗”这类**同意弹窗**：app / application / disk image / document 共用同一句问句，所以一条短语即可覆盖多种对象。判定仍要求 owner 是 `CoreServicesUIAgent`；动作永远是 `Cancel`，**绝不点 `Open`**。

新增的屏幕录制 / 本地网络 / 蓝牙短语只影响“能否识别为 `tcc`”，动作仍是拒绝/取消；除文件访问外，这些 TCC 类型**未逐项真机验证**。

`evidence` 会记录命中的 owner / 短语（如 `owner=CoreServicesUIAgent,gatekeeperPhrase=not opened`），`probe:dump()` 直接可读，用于回答“为什么这样判”。

### 5.2 按钮策略（policy）

选错按钮的后果不对称，所以策略是**白名单 + 硬编码黑名单**：

| kind | 第一优先 | 第二优先 | 永不选择 |
|------|----------|----------|----------|
| `gatekeeper` | `Cancel` / `取消` | `Done` / `完成`（新版「未验证」弹窗没有 Cancel，安全出口是 Done） | `Move to Trash`、`Open`（放行/破坏性按钮）等 |
| `tcc` / `tcc_file_access` | `Don’t Allow` / `Do Not Allow` / `Deny` / `不允许` / `拒绝` / `不予允许` | `Cancel` / `取消`（记 `reason=fallback_cancel`） | `Allow` / `OK` 等放行按钮；注意 `Done` 不允许用于 tcc 分支 |

硬编码永不选择（任何配置都无法放开）：`ok`、`allow`、`open`、`open anyway`、`still open`、`move to trash`、`delete`、`好`、`允许`、`打开`、`仍要打开`、`移到废纸篓`、`删除`。

互联网下载确认弹窗的按钮是 `Cancel` / `Open`：策略选 `Cancel`；`Open` 与 `Open Anyway` 一样在永久黑名单里，任何配置都不会被选中。

其它安全规则：

- 只有 `enabled == true` 的按钮才可能被选中。
- 同一归一化标题出现多次（哪怕其中一个是 disabled）→ 视为歧义，返回 `none`，不点击。
- 返回给点击层的 `buttonTitle` 始终是快照里的**原始字符串**，点击时做精确匹配，不做模糊匹配、不按坐标点。
- 分类结果是 `app_dialog` / `not_dialog`，或策略返回 `none`（没有安全按钮/按钮歧义）→ 一律跳过，让弹窗继续挂着。

### 5.3 超时状态机（manager）

1. **发现**：watcher 抓到弹窗 → `ax.snapshot()` → `manager:scan(snapshot)`。
2. **预判**：`classify` → `kind`；只有 `tcc_file_access` / `tcc` / `gatekeeper` 才继续。`policy.decide` 得到的 `action` 必须非 `none` 且 `buttonTitle` 非空，否则不建计时器（debug `skip`，同 key 只记一次）。
3. **计时**：建 `timeout`（默认 15s）计时器，写 `detected` 日志（app / pid / kind / action / buttonTitle / timeout / key / 时间）。
4. **用户提前处理**：窗口销毁或补扫发现已抓不到 → `close(key)`，取消计时器，写 `closed_pending`，**不点击**。
5. **到点复核**：重新 `capture(key)` 抓快照：
   - 窗口没了 → `closed_before_timeout`，不点击；
   - `fingerprint` 与检测时不同 → `aborted_changed`，不点击；
   - 重新 `classify` + `decide`，`action` 或 `buttonTitle` 与检测时不一致 → `aborted_policy_changed`，不点击。
6. **点击**：三项全部通过才按原始标题精确定位唯一且 enabled 的按钮并 `AXPress`。失败写 `press_failed`（error）。点击前先标记“已处理”，避免验证阶段窗口重绘又触发新一轮。
7. **验证**：`verifyDelay`（默认 1.0s）后重新抓取；窗口消失 → `result_success`；仍在 → 最多 `verifyAttempts`（默认 2）次，最终仍在 → `result_unknown`（warn）。验证期间收到窗口关闭事件 → 直接记 `result_success`，`reason=window_closed`。
8. **dryRun**：只写 `dry_run`（记录“将点击哪个按钮”），不点击；按契约仍进入验证，因此**通常会以 `result_unknown` 结束，这是预期现象**。
9. **多弹窗**：每个窗口以 `pid:windowID` 为 key 独立计时，互不影响。

### 5.4 去重与重载

- 同一 key、同一 `fingerprint` 的重复 `scan` **不重置计时**（避免每次 AX 通知都刷新 15 秒）。
- 同一窗口内容变了（`fingerprint` 变化）→ 取消旧计时器，按新快照重新计时，写 `changed_restart`（warn）。
- 处理过的 key 进入 `done`，直到窗口关闭（`close`）才允许重新检测。
- Reload Config / `stop()` 会取消所有检测与验证计时器并清空状态；累计计数保留，便于 `probe` 观察历史。

---

## 6. 安装与配置

### 6.1 前置条件

**必须给 Hammerspoon 授予「辅助功能」权限**，否则 AX 读取和点击都会失败（只留下日志，不会误点）：

- 系统设置 → 隐私与安全性 → 辅助功能 → 勾选 Hammerspoon。
- Console 里可用 `hs.accessibilityState()` 确认。

安装方式见 [README](../README.md)（git clone / Release zip / 手工复制到 `~/.hammerspoon/Spoons/`，三选一）。安装后，在你的 `~/.hammerspoon/init.lua` 中启用：

```lua
hs.loadSpoon("DialogGuard")
spoon.DialogGuard:start({
	enabled = true,
	timeout = 15,
	debug = false,
})
```

改完菜单栏 **Hammerspoon → Reload Config** 生效。`start()` 是幂等的，重复调用返回同一实例。

### 6.2 配置字段

配置是**浅合并**：只写想改的字段，`nil` 不会覆盖默认值。

| 字段 | 默认值 | 说明 |
|------|--------|------|
| `enabled` | `true` | 总开关。`false` 时只记 `disabled` 日志，不安装 watcher |
| `timeout` | `15` | 检测到目标弹窗后等多少秒才动手；`< 0` 按 0 处理 |
| `debug` | `false` | 输出 debug 级日志（`skip`、`observer_attached` 等）；debug 日志默认不落盘 |
| `dryRun` | `false` | 只记录将点击的按钮，不真点；仍走验证，通常最终 `result_unknown` |
| `verifyDelay` | `1.0` | 点击后等多久做第一次结果验证（秒） |
| `verifyAttempts` | `2` | 验证最多抓取次数（`< 1` 按 1 处理） |
| `sweepInterval` | `5.0` | 低频补扫间隔（秒）；`<= 0` 关闭补扫 |
| `logFile` | `~/Library/Logs/DialogGuard.log` | 追加写文件日志；显式传 `false` 关闭（仍输出到 Console） |

调 `timeout` 的取舍：调小能更快释放被阻塞的任务，但用户“正好在点”的窗口会更容易被抢先处理；默认 15s 是留给人工反应的余量。

### 6.3 关闭

- 临时关：你的 `~/.hammerspoon/init.lua` 里 `enabled = false`，Reload Config。
- 彻底关：注释/删掉 `hs.loadSpoon("DialogGuard")` 与 `spoon.DialogGuard:start(...)` 那段，Reload Config。
- 运行时停：Console 执行 `dialogguard.stop()`（重启或 Reload Config 后恢复）。

---

## 7. 日志

默认追加写入 `~/Library/Logs/DialogGuard.log`（可用 `logFile` 覆盖，`false` 关闭文件输出）；同时输出到 Hammerspoon Console，内存里保留最近 200 条供 `probe` 查看。

行格式：`YYYY-MM-DD HH:MM:SS [HH:MM:SS] 事件 key=value ...`，字段顺序固定。以下为真实日志片段（`timeout=15` 为默认值，`timeout=6` 为测试实例）；字段格式与当前一致：

```text
2026-10-22 22:21:23 [22:21:23] detected app=UserNotificationCenter pid=7488 kind=tcc_file_access action=deny buttonTitle=Don’t Allow timeout=15 key=7488:10086 time=1792678883
2026-10-22 22:21:39 [22:21:39] action app=UserNotificationCenter pid=7488 action=deny buttonTitle=Don’t Allow key=7488:10086 fingerprint=37c7e9c3:144
2026-10-22 22:21:39 [22:21:39] result_success action=deny buttonTitle=Don’t Allow attempts=1 reason=window_closed key=7488:10086
```

Gatekeeper（timeout=6 的测试实例）：

```text
2026-10-22 22:18:25 [22:18:25] detected app=CoreServicesUIAgent pid=1010 kind=gatekeeper action=cancel buttonTitle=Cancel timeout=6 key=1010:10021 time=1792678705
2026-10-22 22:18:32 [22:18:32] action app=CoreServicesUIAgent pid=1010 action=cancel buttonTitle=Cancel key=1010:10021 fingerprint=9299825d:214
2026-10-22 22:18:33 [22:18:33] result_success app=CoreServicesUIAgent pid=1010 action=cancel buttonTitle=Cancel attempts=1 key=1010:10021
```

事件表：

| 事件 | 级别 | 含义 |
|------|------|------|
| `started` / `disabled` | info | 启动成功（含 timeout / dryRun / debug / sweepInterval）/ 配置为关闭 |
| `detected` | info | 已建计时器 |
| `skip` | debug | 非目标弹窗、`app_dialog` 或策略 `none`；同 key 只记一次 |
| `changed_restart` | warn | 同窗口内容变了，取消旧计时、按新快照重来 |
| `closed_pending` | info | 还在计时、未点击时窗口被关掉（用户自己处理了） |
| `closed_before_timeout` | info | 到点时窗口已消失，未点击 |
| `aborted_changed` | warn | 到点时 `fingerprint` 变了，放弃点击 |
| `aborted_policy_changed` | warn | 到点时重新判定与检测时不一致，放弃点击 |
| `dry_run` | info | dryRun 模式，只记录将点击的按钮 |
| `action` | info | `AXPress` 已提交（是否关闭由验证确认） |
| `press_failed` | error | `AXPress` 失败（窗口没了 / 按钮没了 / 标题重复 / 按钮禁用 / AX 拒绝） |
| `result_success` | info | 验证确认弹窗已消失；`reason=window_closed` 表示由关闭事件确认 |
| `result_unknown` | warn | 验证次数用尽窗口仍在（无法确认） |
| `internal_error` | error | 依赖调用抛错（classify / decide / capture / after），本次放弃动作 |
| `watcher_started` / `watcher_stopped` | info | watcher 启停（含 sweepInterval） |
| `observer_attached` / `observer_failed` / `observer_start_failed` | debug / warn / warn | 给系统 agent 挂 AX observer 的结果 |

关键约定：**`success` 只在“确认弹窗消失”后记录；无法确认一律记 `unknown`。** 不要把 `action` 当成成功。

---

## 8. Console 诊断

Hammerspoon Console 里（启动后 `_G.dialogguard` 可用）：

| 命令 | 作用 | 是否只读 |
|------|------|----------|
| `dialogguard.probe:windows()` | 列出所有窗口，弹窗打 `*`（确认某窗口到底算不算弹窗） | ✅ 只读 |
| `dialogguard.probe:dump()` | 每个弹窗的 `key/pid/app/subrole/desc/文本/按钮` + `classify` + `planned_action` | ✅ 只读 |
| `dialogguard.probe:tree()` | 弹窗的 AX 元素树（默认深度 6，含 role/subrole/title/value/id/actions） | ✅ 只读 |
| `dialogguard.probe:status()` | 累计计数、待处理计时器、最近 15 条日志 | ✅ 只读 |
| `dialogguard.status()` | 配置摘要（enabled/timeout/dryRun/debug）+ 上述状态 | ✅ 只读 |
| `dialogguard.manager:stats()` / `:pending()` | 原始累计计数 / 按 key 索引的待处理 map（含 `remaining` 剩余秒数） | ✅ 只读 |
| `dialogguard.stop()` | 停 watcher 与所有计时器（Reload Config 后恢复） | ⚠️ 会停止保护 |

排障顺序建议：`windows()` 确认窗口存在 → `dump()` 看 `classify` 与 `planned_action` → `tree()` 看按钮标题是否与白名单一致。

---

## 9. 测试方法与实测结果

### 9.1 单元测试（纯 Lua，不需要 Hammerspoon）

```bash
cd ~/.hammerspoon/Spoons/DialogGuard.spoon
lua tests/run.lua            # 退出码 0=通过，1=失败
./tests/run-tests.sh         # 打印 Lua 版本并透传退出码
```

- 纯逻辑层（config / classify / policy / manager）不 `require` 任何 `hs.*`，任何 Lua 5.4+ 都能跑；本机 Homebrew Lua 5.5.1 下 **103 条全过**。
- 覆盖：subrole 归一化、弯引号/大小写/空白归一化、Gatekeeper 双条件与多代文案（含互联网下载确认弹窗：中英文、owner 不匹配不误判、只有 Open 时 `none`、按钮顺序变化仍选 Cancel）、多类 TCC 权限短语（文件访问 / 屏幕录制 / 本地网络 / 蓝牙）、目录关键字升级、按钮白名单与黑名单（Allow/Open/OK/Move to Trash 永不被选）、同标题歧义、disabled 按钮、多弹窗独立计时、重复 scan 不重置、fingerprint 变化重启、到点复核三条放弃路径、dryRun、press 失败、验证重试、`close()` 各阶段语义、`stop()` 清理。
- 真机行为（AX 读取、`AXPress`、系统是否真的关闭）**不在单测范围内**，必须按 9.2 验证。

### 9.2 真机复现步骤

> ⚠️ **警告**：以下步骤会产生**真实的系统弹窗**，并可能在这台 Mac 上留下这个一次性测试 app 的 TCC 记录。不要在别人的机器、演示或生产时段做；测完删除 `/tmp/dgprobe`，**绝不要在 Gatekeeper 弹窗上点 `Move to Trash`**（会真的删文件）。

**准备 TCC 探针**：一个最小 `.app`，启动时 `opendir()` 受保护目录（把 `Desktop` 换成 `Documents` / `Downloads` 可测另外两个），并把结果写文件（拒绝后应看到 `errno=1`）：

```bash
mkdir -p /tmp/dgprobe && cd /tmp/dgprobe
cat > doc.m <<'EOF'
#import <Cocoa/Cocoa.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>

int main(void) {
	@autoreleasepool {
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

		const char *dir = [[NSHomeDirectory() stringByAppendingString:@"/Desktop"] UTF8String];
		DIR *d = opendir(dir);
		int err = errno;
		FILE *f = fopen("/tmp/dgprobe/doc-result.txt", "w");
		if (f) { fprintf(f, "opendir=%p errno=%d\n", (void *)d, err); fclose(f); }
		if (d) closedir(d);

		NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 300, 320, 160)
			styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
			backing:NSBackingStoreBuffered defer:NO];
		[w setTitle:@"DocProbe"];
		[w makeKeyAndOrderFront:nil];
		[NSApp run];
	}
	return 0;
}
EOF

mkdir -p DocProbe.app/Contents/MacOS
clang -fobjc-arc -framework Cocoa -o DocProbe.app/Contents/MacOS/DocProbe doc.m

cat > DocProbe.app/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleIdentifier</key><string>local.dgprobe.docprobe</string>
	<key>CFBundleExecutable</key><string>DocProbe</string>
	<key>CFBundleName</key><string>DocProbe</string>
	<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF

# ad-hoc 签名（签名状态会影响弹窗宿主与文案，别省这一步）
codesign --force --sign - DocProbe.app
open DocProbe.app
```

弹窗出现后先别点：用 `dialogguard.probe:dump()` 确认能看到、判定为 `tcc_file_access`。想人工验证“拒绝真的生效”时，在 15 秒内点一次 `Don’t Allow`，再看 `/tmp/dgprobe/doc-result.txt`（应为 `errno=1`）。不想被自动处理干扰时，先 `dialogguard.stop()`。

**准备 Gatekeeper 探针**：同样结构的 `.app`（窗口标题 `GKProbe`），构建后按变体处理，再写 quarantine 属性并 `open`：

```bash
# 「已损坏」变体：arm64 + ad-hoc 签名
xattr -w com.apple.quarantine "0081;00000000;Safari;" /tmp/dgprobe/GKProbe.app
open /tmp/dgprobe/GKProbe.app

# 「未验证 / Not Opened」变体：不签名 + x86_64（Apple Silicon 上需 Rosetta）
# 用 clang -arch x86_64 构建同一份源码，不要 codesign
xattr -w com.apple.quarantine "0081;00000000;Safari;" /tmp/dgprobe/GKX86.app
open /tmp/dgprobe/GKX86.app
```

**观察**：以下三种任一即可——Hammerspoon Console 的 `DialogGuard` 分类日志、`~/Library/Logs/DialogGuard.log`、或 `dialogguard.probe:dump()`。每次操作后重新枚举窗口，确认弹窗是否真的消失；TCC 场景还要看探针 app 的输出（`opendir` 是否返回 NULL、`errno` 是否为 1）。

### 9.3 本机实测结论

| 实验 | 触发方式 | 观察结果 |
|------|----------|----------|
| TCC Documents / Desktop / Downloads | 探针启动即 `opendir` | filter `windowCreated` 触发；`Don’t Allow` `AXPress` 后约 1.5s 内窗口消失；`opendir` 返回 NULL、`errno=1`(EPERM) 后继续 |
| Gatekeeper「已损坏」 | quarantine + `open` | filter 看不到；`allWindows`/`app:allWindows` 有；AX observer 的 `AXWindowCreated`/`AXFocusedWindowChanged` 触发；`Cancel` 后窗口消失、进程未启动 |
| Gatekeeper「Not Opened」 | 无签名 x86_64 + quarantine | 文案命中后归为 `gatekeeper`（最初误判为 `app_dialog`，已补齐短语与 `Done` 候选）；按钮 `Move to Trash` / `Done` / `Help`，无 `Cancel`；`AXPress` `Done` 后窗口关闭（GK 窗口数=0）、GKX86 进程未启动，`Move to Trash` 未被触碰 |
| Gatekeeper 互联网下载确认 | 已公证第三方 app（如 TmpDisk）`ditto` 到 /tmp 新路径 + quarantine 后 `open` | 宿主 `CoreServicesUIAgent`、`subrole=AXSystemDialog`、`desc="alert"`；按钮 `Cancel` / `Open` / `Help`；timeout=5 测试实例下 `detected kind=gatekeeper action=cancel buttonTitle=Cancel` → 5s 后 `action` → 1s 后 `result_success`（attempts=1）；弹窗消失、测试 app 进程未启动（`Open` 未被点） |
| 负样本 | MenuBarAgent / ChatGPT / Cua / 通知中心 | 全部 `app_dialog` / `not_dialog`，不建计时器、不点击 |
| 用户提前处理 | 计时期间手动点掉弹窗 | 只记 `closed_pending`，没有 `action` / `result_*` |
| 端到端（真实配置） | TCC / Gatekeeper 各一轮 | `detected` → `action` → `result_success`，`attempts=1` |

---

## 10. 运行要求与技术限制（硬约束）

- **只在已登录图形会话内运行。** Hammerspoon 是 GUI 常驻进程：用户注销后本工具随会话停止；Hammerspoon 崩溃、未启动、配置未加载时**没有任何保护**。
- **锁屏 / 登录窗口 / 快速用户切换期间不可靠。** AX 查询与点击都可能失败，系统也可能把弹窗推迟到解锁后再显示；这几个场景**未实测**，不要把它们当作已被覆盖。
- **只做“拒绝 / 取消”。** 不点允许、不点打开，不绕过 TCC / Gatekeeper，不改系统设置、TCC 数据库，不关 SIP。
- **系统文案/按钮名变化会导致漏处理。** 判定依赖短语与按钮白名单，macOS 改文案时需要同步更新（这是有意的取舍：宁可漏处理，也不误点）。
- **互联网下载确认弹窗的判定依赖问句短语**（如 `are you sure you want to open it`）。系统改文案就会漏处理——同样遵循“宁可漏，不误点 `Open`”。
- **不处理**普通应用弹窗、文件选择框、密码/认证框、通知横幅、菜单栏小组件。
- **不保证请求方正确失败或重试。** 拒绝后请求进程收到的是明确的拒绝（TCC 文件访问实测为 EPERM），但对方是否优雅处理取决于它自己；系统是否会记住这次拒绝、下次是否再弹，本阶段未验证。
- **不能替代 MDM / PPPC 配置。** 需要长期、稳定放行/拒绝时，应在组织层用配置描述文件解决，而不是靠 UI 自动化。
- **点击是“按标题精确定位”**，依赖 AX 结构；窗口不可 AX 访问（未授权、系统异常）时只会失败并留日志，不会盲点。

---

## 11. 资源占用（本机实测）

- 空闲 CPU（5s 补扫）：**0%–0.2%**，偶发峰值 <1%；把补扫调到 2s 时峰值约 2%——这是默认值定在 5s 的原因。
- Hammerspoon 进程 RSS 约 **120MB**（含原有 AutoIme、快捷键等），启用/停用 DialogGuard 差异 **<1MB**。
- 每个待处理弹窗只占：1 个计时器 + 1 份快照 + 1 条 pending 记录；日志内存环形缓冲 200 条。
- 以事件驱动为主（窗口 filter + AX observer），只有低频补扫是定时器。

---

## 12. 故障排查 FAQ

**Q：弹窗出现了但完全没反应？**
A：按顺序查——① `hs.accessibilityState()` 是否为 true，辅助功能是否勾选 Hammerspoon；② `dialogguard.probe:dump()` 看有没有这个弹窗、`classify` 是什么；③ 若 `kind=app_dialog`，说明系统文案没命中短语（需要补代码里的短语表，不是改配置）；④ 看日志里是否有 `detected`，没有 `detected` 说明没建计时器。

**Q：日志里有 `skip`，是不是坏了？**
A：`skip` 是 debug 级，表示“这个窗口不该动”（普通弹窗、通知、或没有安全按钮）。这正是设计意图；打开 `debug=true` 才能看到。

**Q：担心误判、想先观察？**
A：设 `dryRun = true`，它只记 `dry_run` 不点击；观察一段时间日志后再关掉。要立刻停手就 `enabled = false` 并 Reload Config，或 Console 里 `dialogguard.stop()`。

**Q：怎么确认某次点击真的生效了？**
A：看 `result_success`（`attempts` 是第几轮确认；`reason=window_closed` 表示由关闭事件确认）。只有 `action` 没有 `result_success` 说明无法确认，看是否 `result_unknown`。

**Q：日志在哪？**
A：`~/Library/Logs/DialogGuard.log`（追加写），同时进 Hammerspoon Console。日志文件打不开时静默失败，不影响主流程；传 `logFile = false` 可只留 Console。

**Q：怎么跑单测？需要 Hammerspoon 吗？**
A：不需要，`cd ~/.hammerspoon/Spoons/DialogGuard.spoon && lua tests/run.lua`；需要 Lua 5.4+（`brew install lua`）。退出码 0/1。

**Q：为什么 Gatekeeper 弹窗在 `hs.window.filter` 里看不到？**
A：它不在 `visibleWindows()` 里，filter 因此收不到事件；这也是必须加 AX observer 的原因（见 §4）。

**Q：能处理麦克风/相机/屏幕记录的权限弹窗吗？**
A：文本命中 TCC 短语时会按 `tcc` 处理，但本阶段只逐项验证了文件访问（Documents/Desktop/Downloads）。其它类型属于“未验证”。

---

## 13. 后续可做（不在本阶段）

- **告警通知**：`result_unknown` / `press_failed` / 长时间 pending 时通过 Bark / Telegram 提醒（无人值守机器没人盯 Console）。
- **按 App / 按类型配置**：当前只有全局开关与 `kind` 级白名单；可按请求方 bundle id 决定是否接管、或对某类弹窗禁用。
- **SpoonInstall 源注册**：注册到 SpoonInstall 源后可用 `spoon.SpoonInstall:andUse("DialogGuard", { start = true })` 一行安装（尚未做）。
- **补验证**：中文系统文案、锁屏/登录窗口行为、Automation TCC 是否有弹窗。
- **文案维护机制**：系统升级后快速复核短语表（可用 `probe:dump()` 收集新文案）。
