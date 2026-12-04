-- dialogguard/watcher.lua : 弹窗发现与生命周期事件
--
-- 为什么不能只靠 hs.window.filter(本机实测,macOS 27.2):
--   * TCC 文件访问弹窗(UserNotificationCenter 进程)能被 filter 的
--     windowCreated 事件捕获;
--   * 但 Gatekeeper 弹窗(CoreServicesUIAgent 进程)虽然出现在
--     hs.window.allWindows() / app:allWindows() 里,却不在
--     hs.window.visibleWindows() 里,filter 因此看不到、也不会有事件。
--
-- 所以采用三层发现机制,全部事件驱动,另加一个低频兜底扫描:
--   1. hs.window.filter(windowCreated/windowDestroyed):普通 App 对话框、TCC 弹窗;
--   2. hs.axuielement.observer:对系统 agent(CoreServicesUIAgent /
--      UserNotificationCenter / tccd / SecurityAgent)监听 AXWindowCreated,
--      这是抓到 Gatekeeper 弹窗的关键;agent 启动时由 hs.application.watcher 补挂;
--   3. hs.timer 低频补扫(默认 2s,仅遍历上述 agent 的窗口 + 已跟踪弹窗),
--      防止观察者漏事件、或 Hammerspoon 启动时弹窗已经存在。
--
-- 注意:系统弹窗都不属于「普通应用窗口」,不能只用 hs.window.filter。

local M = {}

-- 需要单独盯的 macOS 安全/权限弹窗宿主(按 bundle id 与进程名双匹配,
-- 因为部分系统 agent 没有可读的 bundle id)
local AGENT_BUNDLES = {
	["com.apple.coreservices.uiagent"] = true,
	["com.apple.usernotificationcenter"] = true,
	["com.apple.tccd"] = true,
	["com.apple.securityagent"] = true,
	["com.apple.securityagent.notification"] = true,
}

local AGENT_NAMES = {
	CoreServicesUIAgent = true,
	UserNotificationCenter = true,
	tccd = true,
	SecurityAgent = true,
}

local function isAgent(app)
	if not app then
		return false
	end
	local bundle = app:bundleID()
	if bundle and AGENT_BUNDLES[bundle] then
		return true
	end
	local name = app:name()
	return name ~= nil and AGENT_NAMES[name] == true
end

-- opts:
--   manager       : manager 实例(必需)
--   log           : log.new() 实例(必需)
--   config        : 配置表
--   sweepInterval : 低频补扫间隔秒数,默认 5.0(由 init.lua 注入);<=0 关闭
function M.new(opts)
	opts = opts or {}
	local ax = require("dialogguard.ax")

	local manager = opts.manager
	local log = opts.log
	local sweepInterval = opts.sweepInterval
	if sweepInterval == nil then
		sweepInterval = 5.0
	end

	local state = {
		filter = nil,
		appWatcher = nil,
		observers = {}, -- pid -> observer
		sweepTimer = nil,
		running = false,
	}
	local W = {}

	local function windowKey(win)
		local ok, key = pcall(function()
			local app = win:application()
			local pid = app and app:pid()
			local id = win:id()
			if pid == nil or id == nil then
				return nil
			end
			return string.format("%d:%d", pid, id)
		end)
		if ok then
			return key
		end
		return nil
	end

	-- 抓一个窗口并交给 manager;只有弹窗才值得抓快照
	local function scanWindow(win)
		if not win or not ax.isDialogWindow(win) then
			return
		end
		local snapshot = ax.snapshot(win)
		if snapshot then
			manager:scan(snapshot)
		end
	end

	local function scanAppWindows(pid)
		for _, win in ipairs(ax.appWindows(pid)) do
			scanWindow(win)
		end
	end

	-- ---------- AX observer(系统 agent 的弹窗创建) ----------

	local function detachObserver(pid)
		local observer = state.observers[pid]
		if not observer then
			return
		end
		pcall(function()
			observer:stop()
		end)
		state.observers[pid] = nil
	end

	local function attachObserver(pid)
		if state.observers[pid] then
			return true
		end

		local ok, observer = pcall(hs.axuielement.observer.new, pid)
		if not ok or not observer then
			log:event("warn", "observer_failed", { pid = pid, err = tostring(observer) })
			return false
		end

		local appEl = hs.axuielement.applicationElementForPID(pid)
		if appEl then
			pcall(function()
				observer:addWatcher(appEl, "AXWindowCreated")
				observer:addWatcher(appEl, "AXFocusedWindowChanged")
			end)
		end

		observer:callback(function(_, _, notification)
			-- 收到通知就重扫该 agent 的全部窗口:比解析通知携带的元素更稳
			scanAppWindows(pid)
		end)

		ok = pcall(function()
			observer:start()
		end)
		if not ok then
			log:event("warn", "observer_start_failed", { pid = pid })
			return false
		end

		state.observers[pid] = observer
		log:event("debug", "observer_attached", { pid = pid })
		return true
	end

	-- 遍历当前运行的 agent,补挂观察者(启动时 / 每轮补扫时调用)
	local function ensureObservers()
		for _, app in ipairs(hs.application.runningApplications()) do
			if isAgent(app) then
				attachObserver(app:pid())
			end
		end
	end

	-- ---------- 低频补扫 ----------

	local function sweep()
		ensureObservers()

		for _, app in ipairs(hs.application.runningApplications()) do
			if isAgent(app) then
				scanAppWindows(app:pid())
			end
		end

		-- 关闭检测:manager 里还在计时的弹窗,如果已经抓不到就通知关闭
		for key in pairs(manager:pending()) do
			if not ax.capture(key) then
				manager:close(key)
			end
		end
	end

	-- ---------- 生命周期 ----------

	function W:start()
		if state.running then
			return self
		end
		state.running = true

		-- 1) 普通窗口 + TCC 弹窗
		state.filter = hs.window.filter.new(nil, "DialogGuard")
		state.filter:setOverrideFilter({ visible = true })

		state.filter:subscribe(hs.window.filter.windowCreated, function(win, appName)
			scanWindow(win)
		end)

		state.filter:subscribe(hs.window.filter.windowDestroyed, function(win)
			local key = windowKey(win)
			if key then
				manager:close(key)
			end
		end)

		-- 2) 系统 agent 弹窗(Gatekeeper 等)
		state.appWatcher = hs.application.watcher.new(function(name, event, app)
			if event == hs.application.watcher.launched then
				if isAgent(app) then
					attachObserver(app:pid())
					scanAppWindows(app:pid())
				end
			elseif event == hs.application.watcher.terminated then
				local pid = app and app:pid()
				if pid then
					detachObserver(pid)
				end
			end
		end)
		state.appWatcher:start()

		ensureObservers()

		-- 启动时可能已经有弹窗等着(例如热重载)
		for _, win in ipairs(ax.dialogWindows()) do
			scanWindow(win)
		end

		-- 3) 兜底补扫
		if sweepInterval > 0 then
			state.sweepTimer = hs.timer.doEvery(sweepInterval, sweep)
		end

		log:event("info", "watcher_started", { sweepInterval = sweepInterval })
		return self
	end

	function W:stop()
		if not state.running then
			return self
		end
		state.running = false

		if state.filter then
			pcall(function()
				state.filter:unsubscribeAll()
			end)
			state.filter = nil
		end

		if state.appWatcher then
			pcall(function()
				state.appWatcher:stop()
			end)
			state.appWatcher = nil
		end

		for pid, observer in pairs(state.observers) do
			pcall(function()
				observer:stop()
			end)
			state.observers[pid] = nil
		end

		if state.sweepTimer then
			pcall(function()
				state.sweepTimer:stop()
			end)
			state.sweepTimer = nil
		end

		log:event("info", "watcher_stopped")
		return self
	end

	function W:status()
		local observers = {}
		for pid in pairs(state.observers) do
			observers[#observers + 1] = pid
		end
		table.sort(observers)
		return {
			running = state.running,
			observers = observers,
			sweepInterval = sweepInterval,
		}
	end

	return W
end

return M
