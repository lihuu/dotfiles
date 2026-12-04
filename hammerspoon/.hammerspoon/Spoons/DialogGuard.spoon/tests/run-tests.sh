#!/usr/bin/env bash
# run-tests.sh : DialogGuard 纯逻辑层测试入口
#
# 用途:
#   1) 打印当前 Lua 版本(便于对照 Hammerspoon 自带 Lua 5.4 与本机 lua)
#   2) 运行 tests/run.lua 并原样透传退出码(0=通过,1=失败)
#
# 用法:
#   ./tests/run-tests.sh
#   LUA=/opt/homebrew/bin/lua ./tests/run-tests.sh
#
# 说明:
#   本脚本不依赖 hs.*,也不启动 Hammerspoon;任何 Lua 5.4+ 都能跑。

set -u

cd "$(dirname "$0")/.." || exit 1

LUA_BIN="${LUA:-}"
if [ -z "$LUA_BIN" ]; then
	LUA_BIN="$(command -v lua 2>/dev/null || true)"
fi
if [ -z "$LUA_BIN" ] && [ -x /opt/homebrew/bin/lua ]; then
	LUA_BIN=/opt/homebrew/bin/lua
fi
if [ -z "$LUA_BIN" ]; then
	echo "未找到 lua:请 brew install lua,或用 LUA=/path/to/lua 指定" >&2
	exit 127
fi

echo "== Lua 版本 =="
"$LUA_BIN" -v || true
echo

"$LUA_BIN" tests/run.lua
rc=$?

echo
if [ "$rc" -eq 0 ]; then
	echo "结果:通过(exit 0)"
else
	echo "结果:失败(exit $rc)" >&2
fi

exit "$rc"
