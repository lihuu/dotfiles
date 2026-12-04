# Hammerspoon 配置

本目录为 Hammerspoon 配置与文档。实际运行目录通过符号链接挂到用户家目录：

```text
~/.hammerspoon → hammerspoon/.hammerspoon
```

## 结构

| 路径 | 说明 |
|------|------|
| `.hammerspoon/init.lua` | 入口：快捷键、App 切换、加载 Spoon |
| `.hammerspoon/config.json` | AutoIme 应用/输入法映射与 TUI 标题规则 |
| `.hammerspoon/Spoons/AutoIme.spoon/` | 按 App / 终端标题自动切换输入法 |
| `.hammerspoon/keyboard_remap.lua` | 键盘相关（可选） |
| `.hammerspoon/longshort.lua` | 单键长按/短按检测模块（配合 `init.lua` 尾部的演示绑定） |
| `.hammerspoon/Spoons/DialogGuard.spoon/` | DialogGuard（独立 Spoon）：TCC / Gatekeeper 弹窗超时自动拒绝，含模块、纯 Lua 单测与文档，可单独发布 |
| `docs/auto-ime.md` | **AutoIme 方案调研与设计结论**（现状、标题边界、上报方案、路线图） |
| `legacy/wifi_mic.lua` | 已废弃的 wifi_mic Lua 实现，仅留档（不在运行目录内，不会加载），见 [legacy/README.md](./legacy/README.md) |

## AutoIme（自动输入法）

- **L1**：按 `bundleId` 切换（终端默认英文，聊天/笔记等中文）。  
- **L2**：kitty / Warp 下按窗口标题识别 qwen-code、Grok Build、Claude Code（含 `claudex`）、opencode，在 TUI 内切中文。  

细节、误伤分析（如路径含 `grok`）、以及 **zsh 主动上报** 等后续方案见：

→ [docs/auto-ime.md](./docs/auto-ime.md)

## 长按/短按检测（longshort）

**结论：Hammerspoon 可以识别同一按键的长按与短按**，但 `hs.hotkey` 做不到（只有“按下瞬间”和 repeat 两种形态），需要用 `hs.eventtap` 抓取原始事件自己计时。

实现要点：

- **普通按键**：首次 `keyDown` 记时间，`keyUp` 时算按压时长；用 `keyboardEventAutorepeat` 属性过滤系统自动连发。
- **修饰键**：没有 `keyUp`，用 `flagsChanged` + `rawFlagMasks` 位掩码判断按下/抬起（思路同 `Spoons/LeftRightHotkey.spoon`）。
- **防误触**：按住期间敲过其他键（如把右 Cmd 当组合键用）即视为组合操作，短按/长按回调都不触发。
- **长按即时反馈**：默认 `fireLongOnThreshold = true`，达到阈值立即触发长按、无需等松手；改为 `false` 则全部在松手时判定。
- eventtap 被系统停用时由看门狗定时器自动恢复并清理残留会话。

演示绑定写在 `init.lua` 末尾，**当前处于停用状态**（`LONGSHORT_ENABLED = false`）；把开关改为 `true` 并 Reload Config 即可启用。接入真实功能时替换 `onPressShort` / `onPressLong` 回调，或在该块内继续新增绑定；`longshort.lua` 模块本身保留，随时可用。

选键建议与已知边界：

- 推荐 `rightcmd`、`ralt` 这类“日常单按无功能”的修饰键，或不常用的 F 键。
- **Caps Lock 不适用**：较新 Apple 键盘上该键的切换在固件层完成，Hammerspoon 常规手段拿不到可靠事件；`fn` 键同理部分机型被系统接管。
- 查询键名/键码：Hammerspoon Console 执行 `for k, v in pairs(hs.keycodes.map) do print(k, v) end`。
- 阈值调法：Console 日志会输出每次实测毫秒数（标签为 `longshort`），据此微调 `threshold`。

## DialogGuard（无人值守弹窗超时拒绝）

以独立 Spoon 形式交付（可单独发布/复用），入口在 `init.lua` 末尾：

```lua
hs.loadSpoon("DialogGuard")
spoon.DialogGuard:start({ enabled = false, timeout = 15, debug = false })
```

本仓库默认 **关闭**（交互使用的笔记本会手点授权弹窗，开着会被抢先取消）；无人值守主机（如 Mac mini）改成 `enabled = true` 后 Reload Config。

**结论：能接管三类系统弹窗**——TCC 文件访问确认、Gatekeeper 运行确认（`已损坏` / `未验证`）、Gatekeeper 互联网下载确认（“确定要打开吗”）。默认等 **15 秒**无人处理，才点「取消 / 拒绝」，**绝不点**「允许 / 打开 / 移到废纸篓」。

- 只处理可明确识别的弹窗；普通应用弹窗、文件选择框、密码框一律不动（判不出就跳过）。
- 点击前重新抓快照复核（内容变了就放弃），点后 1 秒重抓，确认弹窗消失才记 `result_success`，否则记 `result_unknown`。
- 诊断：Console 里 `dialogguard.probe:dump()` 看判定、`dialogguard.status()` 看运行状态与最近日志。
- 开关：`init.lua` 里 `enabled` 改 `true` / `false` 后 Reload Config，或整段注释掉。
- 日志：`~/Library/Logs/DialogGuard.log`；单测：`cd .hammerspoon/Spoons/DialogGuard.spoon && lua tests/run.lua`。

已单独开源发布：<https://github.com/lihuu/DialogGuard.spoon>（v1.0.0 Release 提供可解压即用的 `DialogGuard.spoon-1.0.0.zip`；安装/配置见仓库 README，中英双语）。

- Spoon 说明（安装/配置）：[Spoons/DialogGuard.spoon/README.md](./.hammerspoon/Spoons/DialogGuard.spoon/README.md)
- 完整可行性验证、能力矩阵与限制：[中文](./.hammerspoon/Spoons/DialogGuard.spoon/docs/dialog-guard.md) / [English](./.hammerspoon/Spoons/DialogGuard.spoon/docs/dialog-guard.en.md)

## 生效

菜单栏 **Hammerspoon → Reload Config**。

说明：`hs.ipc` 用于从终端执行 `hs -c '…'` 遥控 Hammerspoon，与标题检测无关；当前入口已加载 ipc。
