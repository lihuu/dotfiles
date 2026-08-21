## 一些有用的脚本

- `inspect-fileproviderd.sh`: 检查 `fileproviderd` 正在服务的 File Provider 域、最近日志和可选的短时 `fs_usage` 采样
- `daily-summary.sh`: 每日工作总结材料收集器。纯 shell 预检查 dotfiles 仓库当日是否有 git 提交或未提交改动，无改动则输出 `NO_CHANGES` 并退出（零 token 跳过信号）；有改动时收集 git 提交历史、未提交改动和 zcode 对话历史，输出结构化 Markdown 到 stdout。实际的"大模型总结 + 写入 Obsidian"由 ZCode 内置 cron 每天 18:00 触发完成。手动运行：

  ```bash
  bash scripts/daily-summary.sh                            # 检查今天
  SUMMARY_DATE=2026-07-23 bash scripts/daily-summary.sh    # 测试历史日期
  ```
- `install-herdr-skill.sh`: 把 herdr 官方 agent skill 安装为"主副本 + 全量软链"模式：主副本 `~/.agents/skills/herdr/SKILL.md`（`herdr --skill` 动态生成），软链覆盖所有 Agent 的 skills 目录（claude/codex/opencode 等 61 处）。让跑在 herdr 窗格里的任意主 agent 具备"自己发起多 agent 协作"的能力：自行决定窗格布局、派发任务、收集汇总。herdr 升级后重跑刷新主副本即可全量生效：

  ```bash
  bash scripts/install-herdr-skill.sh
  ```