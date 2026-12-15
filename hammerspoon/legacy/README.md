# hammerspoon/legacy

已停用、仅留档的旧实现。**不会被加载**——Hammerspoon 运行目录是 `hammerspoon/.hammerspoon`
（`~/.hammerspoon` 符号链接指向它），本目录只是仓库里的历史归档。

## wifi_mic.lua

- **状态**：已废弃（`init.lua` 里对应的 `require("wifi_mic")` 已注释）。
- **替代方案**：`wifi-mic` 仓库的 Rust 版 `wifi-mic-bridge`，通过
  `wifi-mic-bridge --install` 安装 LaunchAgent 守护，配置在 `~/.config/wifi-mic/config`。
- **来源**：从 `~/git/wifi-mic/hammerspoon/wifi_mic.lua`（wifi-mic@`df64775`，2026-11-23）
  复制到此的快照，**规范副本以上游仓库为准**，这份不再维护。
- **为何不直接软链到上游**：仓库里指向本机绝对路径的软链在别的机器上会变成断链，
  也会把本机目录结构写进公开仓库，所以这里存的是静态快照。

恢复旧实现（不推荐，仅在需要对比 / 排障时）：

```bash
mv ~/git/dotfiles/hammerspoon/legacy/wifi_mic.lua ~/.hammerspoon/wifi_mic.lua
# 然后把 ~/.hammerspoon/init.lua 里的 require("wifi_mic") 解注释
```
