-- dialogguard/init.lua : DialogGuard 入口(装配 + 生命周期)
--
-- 目标:macOS 无人值守环境下,系统权限/安全确认弹窗长时间无人处理时,
-- 超时后自动点击「拒绝 / 取消」,让被阻塞的程序尽快失败或继续,而不是
-- 无限期挂起。它不是提权工具:绝不点「允许 / 打开 / 仍要打开」。
--
-- 设计:
--   * 纯逻辑(classify/policy/manager)不依赖 hs.*,可被 tests/run.lua 单测;
--   * 本文件只做装配:log + manager + watcher + probe,并暴露到 Console;
--   * 发现机制见 watcher.lua(窗口 filter + AX observer + 低频补扫);
--   * 只有「超时后弹窗仍在、指纹没变、拒绝/取消按钮仍唯一存在」才动手;
--   * 点击后必须重新抓取确认弹窗消失,才记 success,否则记 unknown。
--
-- 用法(由 Spoon 入口 DialogGuard.spoon/init.lua 调用,一般不直接 require):
--   hs.loadSpoon("DialogGuard")
--   spoon.DialogGuard:start({
--       enabled = true,   -- 总开关
--       timeout = 15,     -- 等待秒数,超时后拒绝/取消
--       debug   = false,  -- true 输出 debug 日志
--   })
--
--   -- Hammerspoon Console 里:
--   dialogguard.probe:dump()    -- 看当前弹窗的 AX 信息与判定
--   dialogguard.probe:tree()    -- 看 AX 元素树
--   dialogguard.status()        -- 看运行状态与最近日志
--   dialogguard.stop()          -- 手动停止(重载配置会自动清理)
--
-- 已知限制(详见 hammerspoon/docs/dialog-guard.md):
--   * 锁屏 / 登录窗口 / 快速用户切换期间,AX 查询与点击都不可靠,
--     系统也可能把弹窗推迟到解锁后再显示;
--   * Hammerspoon 只运行在已登录的图形会话内,用户注销后本工具随之停止;
--   * 未授予 Hammerspoon「辅助功能」权限时,AX 读取/点击都会失败(只记日志);
--   * 不同 macOS 版本的弹窗文案/按钮会变,分类与按钮白名单需要随之维护。

local configModule = require("dialogguard.config")
local classifyModule = require("dialogguard.classify")
local policyModule = require("dialogguard.policy")
local managerModule = require("dialogguard.manager")
local watcherModule = require("dialogguard.watcher")
local probeModule = require("dialogguard.probe")
local logModule = require("dialogguard.log")
local ax = require("dialogguard.ax")

local M = {}

M.instance = nil

-- 运行期默认值(纯逻辑默认值见 config.lua,这里补上 watcher 的兜底扫频率
-- 与日志文件:无人值守机器没人盯 Console,所以默认落一份文件日志;
-- 传 logFile=false 可关闭)
local RUNTIME_DEFAULTS = {
	sweepInterval = 5.0,
	logFile = (os.getenv("HOME") or "") .. "/Library/Logs/DialogGuard.log",
}

local function build(overrides)
	local runtime = configModule.merge(RUNTIME_DEFAULTS, overrides)
	local config = configModule.load(runtime)

	local log = logModule.new({
		debug = config.debug,
		file = config.logFile or nil,
	})

	local manager = managerModule.new({
		config = config,
		classify = function(snapshot)
			return classifyModule.classify(snapshot, config)
		end,
		decide = function(snapshot, classification)
			return policyModule.decide(snapshot, classification, config)
		end,
		now = os.time,
		after = function(seconds, fn)
			return hs.timer.doAfter(seconds, fn)
		end,
		capture = ax.capture,
		press = ax.press,
		log = function(level, event, detail)
			log:event(level, event, detail)
		end,
	})

	local probe = probeModule.new({
		manager = manager,
		log = log,
		config = config,
		classify = function(snapshot)
			return classifyModule.classify(snapshot, config)
		end,
		decide = function(snapshot, classification)
			return policyModule.decide(snapshot, classification, config)
		end,
	})

	local instance = {
		config = config,
		log = log,
		manager = manager,
		probe = probe,
		watcher = nil,
	}

	function instance:stop()
		if self.watcher then
			self.watcher:stop()
			self.watcher = nil
		end
		self.manager:stop()
		if M.instance == self then
			M.instance = nil
		end
	end

	function instance:status()
		local lines = {}
		lines[#lines + 1] = string.format("enabled=%s timeout=%s dryRun=%s debug=%s",
			tostring(self.config.enabled), tostring(self.config.timeout),
			tostring(self.config.dryRun), tostring(self.config.debug))
		lines[#lines + 1] = self.probe:status()
		local text = table.concat(lines, "\n")
		print(text)
		return text
	end

	return instance
end

-- 启动(幂等:重复调用返回同一实例)
function M.start(overrides)
	if M.instance then
		return M.instance
	end

	local instance = build(overrides)
	M.instance = instance

	-- 暴露到 Console:_G.dialogguard
	_G.dialogguard = M
	M.probe = instance.probe
	M.config = instance.config
	M.log = instance.log
	M.manager = instance.manager

	if not instance.config.enabled then
		instance.log:event("info", "disabled", { reason = "config.enabled=false" })
		return instance
	end

	local watcher = watcherModule.new({
		manager = instance.manager,
		log = instance.log,
		config = instance.config,
		sweepInterval = instance.config.sweepInterval,
	})
	instance.watcher = watcher
	instance.probe.watcher = watcher
	watcher:start()

	-- 配置重载/退出时显式清理监听器与计时器。
	-- Hammerspoon 会调用 hs.shutdownCallback,但用户 init.lua 里也可能设置过,
	-- 所以这里链式包装:先停 DialogGuard,再调用用户原有回调。
	local previousShutdown = hs.shutdownCallback
	hs.shutdownCallback = function()
		if M.instance then
			local current = M.instance
			M.instance = nil
			current:stop()
		end
		if previousShutdown then
			previousShutdown()
		end
	end

	instance.log:event("info", "started", {
		timeout = instance.config.timeout,
		dryRun = instance.config.dryRun,
		debug = instance.config.debug,
		sweepInterval = instance.config.sweepInterval,
	})

	return instance
end

function M.stop()
	if M.instance then
		M.instance:stop()
		M.instance = nil
	end
end

function M.status()
	if not M.instance then
		print("dialogguard: not running (call dialogguard.start())")
		return
	end
	return M.instance:status()
end

return M
