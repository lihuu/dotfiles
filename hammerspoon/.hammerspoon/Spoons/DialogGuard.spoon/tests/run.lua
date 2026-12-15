-- tests/run.lua : DialogGuard 纯逻辑层测试入口
--
-- 用法:
--   cd hammerspoon/.hammerspoon/Spoons/DialogGuard.spoon && lua tests/run.lua
--   ./tests/run-tests.sh                     # 顺带打印 Lua 版本并透传退出码
--
-- 设计:
--   * 不依赖 hs.*、不依赖第三方测试框架;自带极简断言(assertEqual/
--     assertTrue/assertNil/...),失败时打印断言信息 + traceback。
--   * 每个 test_*.lua 返回 function(t),由本文件提供 t.case / 断言 / t.snapshot
--     等工具;按 config→classify→policy→manager 顺序依次执行。
--   * 退出码:0 = 全部通过,1 = 有失败(便于 CI 或 run-tests.sh 判断)。
--
-- 边界:
--   * require 的路径由本文件根据 arg[0] 反推,允许从 dialogguard 目录或用
--     绝对路径直接运行;找不到测试文件时按失败处理,不静默跳过。

--------------------------------------------------------------------
-- 解析模块根目录,让 require("dialogguard.classify") 之类可用
--------------------------------------------------------------------

local scriptPath = (arg and arg[0]) or "tests/run.lua"
local root = scriptPath:match("^(.*)[/\\]tests[/\\]run%.lua$")
if root == nil or root == "" then
	root = "."
end

package.path = table.concat({
	root .. "/lib/?.lua",
	root .. "/lib/?/init.lua",
	root .. "/?.lua",
	root .. "/tests/?.lua",
	package.path,
}, ";")

--------------------------------------------------------------------
-- 极简断言 / 用例执行
--------------------------------------------------------------------

local passed = 0
local failed = 0
local failures = {}

local function valueToString(value)
	if type(value) == "string" then
		return string.format("%q", value)
	end
	if type(value) == "table" then
		return "<table>"
	end
	return tostring(value)
end

-- 抛 table,让 xpcall 处理器同时拿到断言信息和 traceback
local function fail(message, level)
	error({
		message = message,
		traceback = debug.traceback("", (level or 2) + 1),
	}, 0)
end

local function formatError(err)
	if type(err) == "table" then
		return tostring(err.message or err) .. "\n" .. tostring(err.traceback or "")
	end
	return tostring(err)
end

local function runCase(name, fn)
	local ok, err = xpcall(fn, formatError)
	if ok then
		passed = passed + 1
		io.write(string.format("  ok   %s\n", name))
	else
		failed = failed + 1
		io.write(string.format("  FAIL %s\n", name))
		local text = formatError(err)
		for line in (text .. "\n"):gmatch("([^\n]*)\n") do
			io.write("       " .. line .. "\n")
		end
		failures[#failures + 1] = name
	end
end

local t = {}

function t.case(name, fn)
	runCase(name, fn)
end

function t.assertEqual(actual, expected, label)
	if actual ~= expected then
		local prefix = label and (label .. ": ") or ""
		fail(string.format(
			"%s期望 %s,实际 %s",
			prefix,
			valueToString(expected),
			valueToString(actual)
		), 2)
	end
end

function t.assertNotEqual(actual, unexpected, label)
	if actual == unexpected then
		local prefix = label and (label .. ": ") or ""
		fail(string.format("%s期望不等于 %s", prefix, valueToString(unexpected)), 2)
	end
end

function t.assertTrue(value, label)
	if not value then
		local prefix = label and (label .. ": ") or ""
		fail(prefix .. "期望真值,实际 " .. valueToString(value), 2)
	end
end

function t.assertFalse(value, label)
	if value then
		local prefix = label and (label .. ": ") or ""
		fail(prefix .. "期望假值,实际 " .. valueToString(value), 2)
	end
end

function t.assertNil(value, label)
	if value ~= nil then
		local prefix = label and (label .. ": ") or ""
		fail(prefix .. "期望 nil,实际 " .. valueToString(value), 2)
	end
end

function t.assertNotNil(value, label)
	if value == nil then
		local prefix = label and (label .. ": ") or ""
		fail(prefix .. "期望非 nil", 2)
	end
end

function t.assertType(value, expectedType, label)
	if type(value) ~= expectedType then
		local prefix = label and (label .. ": ") or ""
		fail(string.format(
			"%s期望类型 %s,实际 %s(%s)",
			prefix,
			expectedType,
			type(value),
			valueToString(value)
		), 2)
	end
end

function t.assertMatch(value, pattern, label)
	if type(value) ~= "string" or not value:find(pattern) then
		local prefix = label and (label .. ": ") or ""
		fail(string.format(
			"%s期望匹配 %q,实际 %s",
			prefix,
			pattern,
			valueToString(value)
		), 2)
	end
end

-- 断言 fn 会抛错(用于校验入参检查)
function t.assertError(fn, label)
	local ok = pcall(fn)
	if ok then
		local prefix = label and (label .. ": ") or ""
		fail(prefix .. "期望抛出错误,实际正常返回", 2)
	end
end

-- 按契约构造 snapshot;over 覆盖字段(用 pairs 浅合并)
function t.snapshot(over)
	local snapshot = {
		key = "1010:9947",
		pid = 1010,
		appName = "UserNotificationCenter",
		bundleID = "com.apple.UserNotificationCenter",
		role = "AXWindow",
		subrole = "AXSystemDialog",
		title = "",
		desc = "alert",
		texts = { "“DocProbe” would like to access files in your Documents folder." },
		buttons = {
			{ title = "Don’t Allow", identifier = "action-button-2", enabled = true, index = 1 },
			{ title = "Allow", identifier = "action-button-1", enabled = true, index = 2 },
		},
		fingerprint = "fp-tcc-docprobe",
		capturedAt = 1761130000,
	}

	for k, v in pairs(over or {}) do
		snapshot[k] = v
	end

	return snapshot
end

--------------------------------------------------------------------
-- 执行各测试文件
--------------------------------------------------------------------

local suites = {
	{ name = "config/classify", module = "test_classify" },
	{ name = "policy", module = "test_policy" },
	{ name = "manager", module = "test_manager" },
}

io.write(string.format("%s | 模块根目录: %s\n", _VERSION, root))

for _, suite in ipairs(suites) do
	io.write(string.format("\n== %s ==\n", suite.name))

	local ok, mod = pcall(require, suite.module)
	if not ok then
		failed = failed + 1
		failures[#failures + 1] = suite.name .. "(加载失败)"
		io.write(string.format("  FAIL 加载 %s.lua: %s\n", suite.module, tostring(mod)))
	else
		local okRun, errRun = xpcall(function()
			mod(t)
		end, formatError)
		if not okRun then
			failed = failed + 1
			failures[#failures + 1] = suite.name .. "(执行中断)"
			io.write(string.format("  FAIL 执行中断: %s\n", formatError(errRun)))
		end
	end
end

--------------------------------------------------------------------
-- 汇总
--------------------------------------------------------------------

io.write(string.format("\n----------------------------------------\n"))
io.write(string.format("通过 %d 条,失败 %d 条\n", passed, failed))
if failed > 0 then
	io.write("失败用例:\n")
	for _, name in ipairs(failures) do
		io.write("  - " .. name .. "\n")
	end
	io.write("结果:FAIL\n")
	os.exit(1)
end

io.write("结果:PASS\n")
os.exit(0)
