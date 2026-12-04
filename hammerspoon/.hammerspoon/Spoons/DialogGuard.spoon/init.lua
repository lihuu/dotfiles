-- DialogGuard.spoon : macOS 无人值守弹窗超时拒绝
--
-- 背景:
--   Mac mini 这类长期无人值守的 macOS 主机上,系统权限弹窗(TCC)与
--   Gatekeeper 运行确认弹窗出现后如果没人点,会一直挂着,把后台任务
--   (Hermes / Coding Agent / cron 等)卡死。
--
-- 本 Spoon 只做一件事:识别这几类系统弹窗,等待 N 秒(默认 15s),
-- 仍无人处理时点击「拒绝 / 取消」,让被阻塞的进程尽快失败或继续。
-- 它不绕过 TCC / Gatekeeper、不提权,也绝不点「允许 / 打开 / 仍要打开」。
--
-- 用法:
--   hs.loadSpoon("DialogGuard")
--   spoon.DialogGuard:start({
--       enabled = true,   -- 总开关
--       timeout = 15,     -- 等待秒数,超时后拒绝/取消
--       debug   = false,  -- true 输出 debug 日志
--   })
--
-- Console 诊断(启动后可用):
--   dialogguard.probe:dump()   -- 当前弹窗的 AX 信息 + 分类 + 拟执行动作
--   dialogguard.status()       -- 运行状态 / 计时器 / 最近日志
--   dialogguard.stop()         -- 手动停止
--
-- 原理、实测结论与限制见 docs/dialog-guard.md;纯逻辑单测见 tests/。
--
-- 目录:
--   lib/dialogguard/  实现模块(classify/policy/manager/ax/watcher/log/probe)
--   tests/            纯 Lua 单测(不需要 Hammerspoon)
--   docs/             可行性验证与设计结论

local obj = {}
obj.__index = obj

obj.name = "DialogGuard"
obj.version = "1.0.0"
obj.author = "lihuu"
obj.homepage = "https://github.com/lihuu/DialogGuard.spoon"
obj.license = "MIT"

-- 默认配置(可在 start 时用参数覆盖)
obj.enabled = true
obj.timeout = 15
obj.debug = false
obj.dryRun = false

-- 把本 Spoon 的 lib/ 目录挂到 package.path,这样 lib/dialogguard/*.lua
-- 可以按 require("dialogguard.xxx") 正常加载。
-- 用 debug.getinfo 取当前 chunk 的真实路径,避免依赖调用栈层级。
local source = (debug.getinfo(1, "S") or {}).source or ""
local spoonRoot = source:match("^@(.*)/[^/]+$") or "."
package.path = table.concat({
	spoonRoot .. "/lib/?.lua",
	spoonRoot .. "/lib/?/init.lua",
	package.path,
}, ";")

local function core()
	return require("dialogguard")
end

-- 启动(幂等:已经启动时返回现有实例)
-- options 可覆盖:enabled / timeout / debug / dryRun / verifyDelay /
-- verifyAttempts / sweepInterval / logFile
function obj:start(options)
	local opts = {
		enabled = self.enabled,
		timeout = self.timeout,
		debug = self.debug,
		dryRun = self.dryRun,
	}
	if type(options) == "table" then
		for key, value in pairs(options) do
			opts[key] = value
		end
	end

	local instance = core().start(opts)
	self.instance = instance
	self.config = instance.config
	self.probe = instance.probe
	self.manager = instance.manager
	self.log = instance.log

	return instance
end

function obj:stop()
	core().stop()
	self.instance = nil
	return self
end

function obj:status()
	if not self.instance then
		print("DialogGuard: not running (call spoon.DialogGuard:start())")
		return nil
	end
	return core().status()
end

function obj:isRunning()
	return self.instance ~= nil
end

return obj
