#!/bin/bash
# install-herdr-skill.sh
#
# 把 herdr 官方 agent skill（herdr --skill）安装为"主副本 + 全量软链"：
#   主副本:  ~/.agents/skills/herdr/SKILL.md
#            （~/.agents/skills 是 Agent Skills 通用兼容位置，很多 agent 直接读取；
#              也是本机技能体系的主源，其余目录均为软链指向它）
#   软链:    其他所有 ~/.xxx/skills/herdr -> 主副本
#
# herdr 升级后重跑本脚本刷新主副本，全量生效。
#
# 用法：直接运行，无需参数。

set -euo pipefail

command -v herdr >/dev/null || { echo "错误: 未找到 herdr，请先安装" >&2; exit 1; }

MASTER="$HOME/.agents/skills/herdr"

# 0. 主副本必须是真实目录，防止历史残留软链导致循环引用
if [ -L "$MASTER" ]; then
    rm "$MASTER"
fi
if [ -e "$MASTER" ] && [ ! -d "$MASTER" ]; then
    rm -rf "$MASTER"
fi

# 1. 刷新主副本
mkdir -p "$MASTER"
herdr --skill > "$MASTER/SKILL.md"
echo "主副本已刷新: $MASTER/SKILL.md ($(wc -l < "$MASTER/SKILL.md") 行)"

# 2. 收集所有目标目录（opencode 全局目录 + 全部 ~/.xxx/skills，排除主副本自身）
TARGETS=("$HOME/.config/opencode/skills")
while IFS= read -r dir; do
    TARGETS+=("$dir")
done < <(ls -d "$HOME"/.*/skills 2>/dev/null | grep -v '\.agents/skills$')

# 3. 逐个替换为软链（已有硬拷贝的先删）
linked=0
for dir in "${TARGETS[@]}"; do
    [ -d "$dir" ] || continue
    if [ -e "$dir/herdr" ] && [ ! -L "$dir/herdr" ]; then
        rm -rf "$dir/herdr"
    fi
    ln -sfn "$MASTER" "$dir/herdr"
    linked=$((linked + 1))
done

echo "已软链到 $linked 个 skills 目录"
echo
echo "完成。herdr 升级后重跑: bash scripts/install-herdr-skill.sh"
