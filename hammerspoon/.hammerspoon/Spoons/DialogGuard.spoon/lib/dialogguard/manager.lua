-- manager.lua : DialogGuard 状态机(检测 → 计时 → 到点复核 → 点击 → 验证)
--
-- 背景:
--   无人值守期间,TCC 文件访问弹窗和 Gatekeeper「已损坏」弹窗会一直挂着,
--   阻塞后续任务。DialogGuard 的策略是:检测到目标弹窗后先等 timeout 秒,
--   如果人还没处理,才替人点"最安全"的拒绝/取消按钮。
--
-- 设计:
--   * 纯状态机 + 依赖注入(deps):本文件不 require 任何 hs.*,也不自己读 AX。
--     ax.lua / watcher.lua / init.lua 负责把真实能力接进来;tests/* 用假时钟
--     和桩函数接入。这样逻辑可以完全在 Homebrew Lua 下跑。
--   * 到点复核是核心安全机制:计时结束时重新抓一次快照,并重新 classify /
--     decide。只要出现"窗口没了 / 内容变了(fingerprint 变化)/ 按钮策略变了"
--     中的任一情况,就放弃点击并 mark done,绝不凭旧快照盲点。
--   * 所有不确定的分支都落到"不点击":宁可弹窗继续挂着,也不误点放行或
--     破坏性按钮。
--
-- 边界:
--   * 只认契约里的 snapshot 字段;fingerprint 缺失时用关键字段拼一个稳定的
--     兜底串(算法不必与 ax.lua 相同,只要求同一快照得到同一结果)。
--   * 同一个 key 同时最多一个检测计时器;内容变化时取消旧计时、按新快照重来。
--   * done[key] 表示"这个窗口已经处理过",close(key) 才清除;在此期间 scan
--     一律忽略,避免验证阶段的短暂重绘又触发一轮点击。
--   * close(key) 在"刚点过、验证还没跑完"的阶段视为最强的成功证据
--     (windowDestroyed / 补扫都走这里),直接记 result_success 并清状态;
--     只有"还在计时、没点过"就被关掉时才计 closed。
--   * dryRun=true 时只记 dry_run 日志,不调用 press;按契约仍然进入验证流程
--     (因此 dryRun 场景下通常最终会记 result_unknown,属于预期现象)。
--   * stop() 取消所有检测/验证计时器并清空运行时状态;stats 里的累计计数保留,
--     方便 probe 观察历史。
--   * 依赖桩抛错时记 internal_error(error 级)并放弃本次动作,不向外抛。
--   * 所有日志 detail 一律 table,由调用方格式化。
--
-- 日志事件(level):
--   detected(info)                已建立计时器
--   skip(debug)                   非目标/策略 none,同 key 只记一次
--   changed_restart(warn)         fingerprint 变化,取消旧计时重新计时
--   closed_before_timeout(info)   到点时窗口已消失
--   aborted_changed(warn)         到点时 fingerprint 变了,放弃点击
--   aborted_policy_changed(warn)  到点时重新判定结果与检测时不一致,放弃点击
--   dry_run(info)                 dryRun 模式,只记录将点击的按钮
--   action(info)                  press 成功
--   press_failed(error)           press 失败
--   result_success(info)          验证时窗口已消失,或验证期间被 close 确认关闭
--                                 (后者 detail.reason="window_closed")
--   closed_pending(info)          还在计时、未点击时窗口就被关掉(用户自己处理了)
--   result_unknown(warn)          验证次数用尽窗口仍在
--   internal_error(error)         依赖桩(classify/decide/capture/after)抛错

local M = {}

-- 与 config.lua 的默认值保持一致。这里不 require config,避免模块加载路径
-- (require("config") vs require("dialogguard.config"))耦合;调用方应注入
-- config.lua 合并后的配置,缺省值只是"没注入时也能安全跑"的兜底。
local DEFAULT_TIMEOUT = 15
local DEFAULT_VERIFY_DELAY = 1.0
local DEFAULT_VERIFY_ATTEMPTS = 2

--------------------------------------------------------------------
-- 小工具
--------------------------------------------------------------------

-- 浅合并两个表,用于日志字段拼装(base 不会被改)
local function extend(base, extra)
	local out = {}
	for k, v in pairs(base or {}) do
		out[k] = v
	end
	for k, v in pairs(extra or {}) do
		out[k] = v
	end
	return out
end

-- 统计 table 里的键数量
local function countKeys(tbl)
	local n = 0
	for _ in pairs(tbl) do
		n = n + 1
	end
	return n
end

-- 安全停止计时器句柄:句柄可能是 nil、普通 table、或 hs.timer 的 userdata
-- (userdata 的方法要通过 __index 取,直接 type 判断会漏掉,所以统一 pcall 取 .stop)
local function safeCancel(handle)
	if handle == nil then
		return
	end
	local ok, stop = pcall(function()
		return handle.stop
	end)
	if not ok or type(stop) ~= "function" then
		return
	end
	pcall(stop, handle)
end

-- 快照指纹:优先用 ax.lua 给的 fingerprint;缺失时用关键字段拼兜底串
local function fingerprintOf(snapshot)
	if type(snapshot) ~= "table" then
		return ""
	end
	if type(snapshot.fingerprint) == "string" and snapshot.fingerprint ~= "" then
		return snapshot.fingerprint
	end

	local parts = { tostring(snapshot.subrole), tostring(snapshot.title) }
	if type(snapshot.texts) == "table" then
		for _, item in ipairs(snapshot.texts) do
			parts[#parts + 1] = tostring(item)
		end
	end
	if type(snapshot.buttons) == "table" then
		for _, button in ipairs(snapshot.buttons) do
			if type(button) == "table" then
				parts[#parts + 1] = tostring(button.title) .. "/" .. tostring(button.identifier)
			end
		end
	end
	return table.concat(parts, "|")
end

--------------------------------------------------------------------
-- 构造
--------------------------------------------------------------------

-- M.new(deps) -> mgr
-- deps 必填:classify, decide, after, capture, press
-- deps 可选:config, now(默认 os.time),log(默认丢弃)
function M.new(deps)
	deps = deps or {}

	assert(type(deps.classify) == "function", "manager.new: 缺少 deps.classify")
	assert(type(deps.decide) == "function", "manager.new: 缺少 deps.decide")
	assert(type(deps.after) == "function", "manager.new: 缺少 deps.after")
	assert(type(deps.capture) == "function", "manager.new: 缺少 deps.capture")
	assert(type(deps.press) == "function", "manager.new: 缺少 deps.press")

	local mgr = setmetatable({}, { __index = M })

	mgr.deps = deps
	mgr.config = type(deps.config) == "table" and deps.config or {}
	mgr.pendingMap = {}   -- key -> 检测计时器条目
	mgr.verifying = {}    -- key -> 验证流程(含计时器句柄)
	mgr.done = {}         -- key -> true,已处理,等 close 清除
	mgr.skipped = {}      -- key -> fingerprint,skip 日志去重

	-- 累计计数,供 probe/status 观察
	mgr.counters = {
		detected = 0,
		skipLogged = 0,
		changedRestart = 0,
		action = 0,
		dryRun = 0,
		pressFailed = 0,
		closedBeforeTimeout = 0,
		abortedChanged = 0,
		abortedPolicyChanged = 0,
		resultSuccess = 0,
		resultUnknown = 0,
		captureFailed = 0,
		internalErrors = 0,
		closed = 0,
	}

	return mgr
end

--------------------------------------------------------------------
-- 内部:配置 / 依赖调用
--------------------------------------------------------------------

function M:_timeout()
	local value = tonumber(self.config.timeout)
	if value == nil then
		value = DEFAULT_TIMEOUT
	end
	if value < 0 then
		value = 0
	end
	return value
end

function M:_now()
	local now = self.deps.now
	if type(now) == "function" then
		local ok, value = pcall(now)
		if ok and type(value) == "number" then
			return value
		end
	end
	return os.time()
end

function M:_log(level, event, detail)
	local log = self.deps.log
	if type(log) ~= "function" then
		return
	end
	-- 日志失败不能影响状态机,吞掉异常
	pcall(log, level, event, detail)
end

-- classify 兜底:桩抛错时返回 nil + 错误信息
function M:_classify(snapshot)
	local ok, result = pcall(self.deps.classify, snapshot)
	if not ok then
		return nil, result
	end
	if type(result) ~= "table" then
		return nil, "classify 返回值不是 table"
	end
	return result, nil
end

-- decide 兜底:桩抛错时返回 nil + 错误信息
function M:_decide(snapshot, classification)
	local ok, result = pcall(self.deps.decide, snapshot, classification)
	if not ok then
		return nil, result
	end
	if type(result) ~= "table" then
		return nil, "decide 返回值不是 table"
	end
	return result, nil
end

-- capture 兜底:返回 snapshot|nil 和错误信息(两者互斥)
function M:_capture(key)
	local ok, result = pcall(self.deps.capture, key)
	if not ok then
		return nil, result
	end
	return result, nil
end

-- press 兜底:返回 ok(布尔)和错误信息
function M:_press(snapshot, buttonTitle)
	local ok, result, err = pcall(self.deps.press, snapshot, buttonTitle)
	if not ok then
		return false, result
	end
	-- 契约是 return ok, err;ok 为 nil/false 视为失败,其余真值视为成功
	if result == nil or result == false then
		return false, err
	end
	return true, nil
end

-- after 兜底:返回 handle 和错误信息
function M:_after(seconds, fn)
	local ok, handle, err = pcall(self.deps.after, seconds, fn)
	if not ok then
		return nil, handle
	end
	return handle, err
end

--------------------------------------------------------------------
-- 对外:检测入口
--------------------------------------------------------------------

-- mgr:scan(snapshot) -> true|false
-- true 表示"这个快照该管"(可能新建了计时器,也可能沿用了已有计时器)
function M:scan(snapshot)
	-- 1) 总开关
	if self.config.enabled == false then
		return false
	end

	if type(snapshot) ~= "table" or snapshot.key == nil then
		self:_log("debug", "skip", { reason = "invalid_snapshot" })
		return false
	end

	local key = tostring(snapshot.key)
	local fingerprint = fingerprintOf(snapshot)

	-- 4) 已处理过:等 close(key) 才允许重新检测
	if self.done[key] then
		return false
	end

	-- 3) 同 key 已有计时器:相同 fingerprint 不重置;不同则重启
	local existing = self.pendingMap[key]
	if existing ~= nil then
		if existing.fingerprint == fingerprint then
			return true
		end

		safeCancel(existing.handle)
		self.pendingMap[key] = nil
		self.counters.changedRestart = self.counters.changedRestart + 1
		self:_log("warn", "changed_restart", {
			key = key,
			app = snapshot.appName,
			pid = snapshot.pid,
			oldFingerprint = existing.fingerprint,
			newFingerprint = fingerprint,
		})
	end

	-- 2) 分类 + 决策;不关心 / 无安全动作的弹窗只记一次 debug skip
	local classification, classifyErr = self:_classify(snapshot)
	if classifyErr ~= nil then
		self.counters.internalErrors = self.counters.internalErrors + 1
		self:_log("error", "internal_error", {
			key = key,
			app = snapshot.appName,
			pid = snapshot.pid,
			step = "classify",
			err = tostring(classifyErr),
		})
		return false
	end

	local kind = classification.kind
	local plan = nil

	if kind == "tcc_file_access" or kind == "tcc" or kind == "gatekeeper" then
		local decideErr
		plan, decideErr = self:_decide(snapshot, classification)
		if decideErr ~= nil then
			self.counters.internalErrors = self.counters.internalErrors + 1
			self:_log("error", "internal_error", {
				key = key,
				app = snapshot.appName,
				pid = snapshot.pid,
				kind = kind,
				step = "decide",
				err = tostring(decideErr),
			})
			return false
		end
	end

	local hasAction = plan ~= nil
		and plan.action ~= nil
		and plan.action ~= "none"
		and type(plan.buttonTitle) == "string"
		and plan.buttonTitle ~= ""

	if not hasAction then
		-- 同 key 只记一次,避免窗口刷新(每次 AX 通知都 scan)时刷屏
		if not self.skipped[key] then
			self.skipped[key] = fingerprint
			self.counters.skipLogged = self.counters.skipLogged + 1
			self:_log("debug", "skip", {
				key = key,
				app = snapshot.appName,
				pid = snapshot.pid,
				kind = kind,
				action = plan and plan.action or nil,
				reason = (plan and plan.reason) or "no_plan",
			})
		end
		return false
	end

	-- 5) 建计时器
	local timeout = self:_timeout()
	local entry = {
		key = key,
		fingerprint = fingerprint,
		snapshot = snapshot,
		classification = classification,
		plan = {
			action = plan.action,
			buttonTitle = plan.buttonTitle,
			reason = plan.reason,
		},
		detectedAt = self:_now(),
		handle = nil,
	}

	self.pendingMap[key] = entry
	self.counters.detected = self.counters.detected + 1
	self:_log("info", "detected", {
		key = key,
		app = snapshot.appName,
		pid = snapshot.pid,
		kind = kind,
		action = plan.action,
		buttonTitle = plan.buttonTitle,
		timeout = timeout,
		time = entry.detectedAt,
	})

	local handle, afterErr = self:_after(timeout, function()
		self:_fire(key, entry)
	end)
	if afterErr ~= nil then
		self.pendingMap[key] = nil
		self.counters.internalErrors = self.counters.internalErrors + 1
		self:_log("error", "internal_error", {
			key = key,
			app = snapshot.appName,
			pid = snapshot.pid,
			step = "after",
			err = tostring(afterErr),
		})
		return false
	end

	entry.handle = handle

	-- 测试桩可能在 after 里同步触发回调,导致 entry 已被移除;
	-- 这种情况下计时器句柄已无用,直接停掉(避免某些桩再次触发)。
	if self.pendingMap[key] ~= entry then
		safeCancel(handle)
	end

	return true
end

--------------------------------------------------------------------
-- 内部:到点处理
--------------------------------------------------------------------

function M:_fire(key, entry)
	-- 已被 close/stop/替换:静默退出
	if self.pendingMap[key] ~= entry then
		return
	end
	self.pendingMap[key] = nil

	local snapshot = entry.snapshot
	local base = {
		key = key,
		app = snapshot.appName,
		pid = snapshot.pid,
	}
	local expected = entry.plan

	-- 6a) 到点重新抓取
	local fresh, captureErr = self:_capture(key)
	if captureErr ~= nil then
		self.counters.captureFailed = self.counters.captureFailed + 1
		self.done[key] = true
		self:_log("error", "internal_error", extend(base, {
			step = "capture",
			err = tostring(captureErr),
		}))
		return
	end

	-- 6b) 窗口已消失:什么都不做
	if fresh == nil then
		self.done[key] = true
		self.counters.closedBeforeTimeout = self.counters.closedBeforeTimeout + 1
		self:_log("info", "closed_before_timeout", extend(base, {
			fingerprint = entry.fingerprint,
		}))
		return
	end

	-- 6c) 内容变了:放弃(可能是别的弹窗复用了同一窗口)
	local freshFingerprint = fingerprintOf(fresh)
	if freshFingerprint ~= entry.fingerprint then
		self.done[key] = true
		self.counters.abortedChanged = self.counters.abortedChanged + 1
		self:_log("warn", "aborted_changed", extend(base, {
			oldFingerprint = entry.fingerprint,
			newFingerprint = freshFingerprint,
		}))
		return
	end

	-- 6d) 重新分类 + 决策,必须与检测时完全一致
	local classification, classifyErr = self:_classify(fresh)
	if classifyErr ~= nil then
		self.done[key] = true
		self.counters.internalErrors = self.counters.internalErrors + 1
		self:_log("error", "internal_error", extend(base, {
			step = "classify_at_fire",
			err = tostring(classifyErr),
		}))
		return
	end

	local plan, decideErr = self:_decide(fresh, classification)
	if decideErr ~= nil then
		self.done[key] = true
		self.counters.internalErrors = self.counters.internalErrors + 1
		self:_log("error", "internal_error", extend(base, {
			step = "decide_at_fire",
			err = tostring(decideErr),
		}))
		return
	end

	local sameAction = type(plan) == "table" and plan.action == expected.action
	local sameButton = type(plan) == "table" and plan.buttonTitle == expected.buttonTitle
	if not sameAction or not sameButton then
		self.done[key] = true
		self.counters.abortedPolicyChanged = self.counters.abortedPolicyChanged + 1
		self:_log("warn", "aborted_policy_changed", extend(base, {
			expectedAction = expected.action,
			expectedButtonTitle = expected.buttonTitle,
			actualAction = type(plan) == "table" and plan.action or nil,
			actualButtonTitle = type(plan) == "table" and plan.buttonTitle or nil,
			reason = type(plan) == "table" and plan.reason or nil,
		}))
		return
	end

	-- 点击前就 mark done:验证阶段窗口重绘/刷新时不会再被 scan 拉起来
	self.done[key] = true

	local action = expected.action
	local buttonTitle = expected.buttonTitle
	local actionFields = extend(base, {
		action = action,
		buttonTitle = buttonTitle,
		fingerprint = entry.fingerprint,
	})

	-- 6e) dryRun:只记录,不点击(按契约仍进入验证)
	if self.config.dryRun == true then
		self.counters.dryRun = self.counters.dryRun + 1
		self:_log("info", "dry_run", actionFields)
		self:_verify(key, base, action, buttonTitle)
		return
	end

	-- 6f) 真点击
	local pressed, pressErr = self:_press(fresh, buttonTitle)
	if pressed then
		self.counters.action = self.counters.action + 1
		self:_log("info", "action", actionFields)
	else
		self.counters.pressFailed = self.counters.pressFailed + 1
		self:_log("error", "press_failed", extend(base, {
			action = action,
			buttonTitle = buttonTitle,
			err = tostring(pressErr),
		}))
	end

	-- 6g) 验证(失败也验证:交给调用方判断结果)
	self:_verify(key, base, action, buttonTitle)
end

--------------------------------------------------------------------
-- 内部:验证
--------------------------------------------------------------------

function M:_verify(key, base, action, buttonTitle)
	local attempts = math.floor(tonumber(self.config.verifyAttempts) or DEFAULT_VERIFY_ATTEMPTS)
	if attempts < 1 then
		attempts = 1
	end

	local delay = tonumber(self.config.verifyDelay) or DEFAULT_VERIFY_DELAY
	if delay < 0 then
		delay = 0
	end

	-- view 里保存动作信息:close() 在验证阶段把"窗口已关闭"当作成功确认时要写日志
	local view = {
		key = key,
		handle = nil,
		action = action,
		buttonTitle = buttonTitle,
		attempt = 0,
	}
	self.verifying[key] = view

	local function finish(level, event, extra)
		if self.verifying[key] == view then
			self.verifying[key] = nil
		end
		self:_log(level, event, extend(base, extra))
	end

	local function check(round)
		-- close()/stop()/重新检测已经接管:放弃本轮验证
		if self.verifying[key] ~= view then
			return
		end
		view.attempt = round

		local fresh, err = self:_capture(key)
		if err ~= nil then
			if self.verifying[key] == view then
				self.verifying[key] = nil
			end
			self.counters.internalErrors = self.counters.internalErrors + 1
			self:_log("error", "internal_error", extend(base, {
				step = "verify_capture",
				err = tostring(err),
			}))
			return
		end

		if fresh == nil then
			self.counters.resultSuccess = self.counters.resultSuccess + 1
			finish("info", "result_success", {
				action = action,
				buttonTitle = buttonTitle,
				attempts = round,
			})
			return
		end

		if round >= attempts then
			self.counters.resultUnknown = self.counters.resultUnknown + 1
			finish("warn", "result_unknown", {
				action = action,
				buttonTitle = buttonTitle,
				attempts = round,
			})
			return
		end

		local handle, afterErr = self:_after(delay, function()
			check(round + 1)
		end)
		if afterErr ~= nil then
			if self.verifying[key] == view then
				self.verifying[key] = nil
			end
			self.counters.internalErrors = self.counters.internalErrors + 1
			self:_log("error", "internal_error", extend(base, {
				step = "verify_after",
				err = tostring(afterErr),
			}))
			return
		end
		if self.verifying[key] == view then
			view.handle = handle
		end
	end

	-- 契约:after(verifyDelay) 之后才做第一次验证抓取
	local handle, afterErr = self:_after(delay, function()
		check(1)
	end)
	if afterErr ~= nil then
		self.verifying[key] = nil
		self.counters.internalErrors = self.counters.internalErrors + 1
		self:_log("error", "internal_error", extend(base, {
			step = "verify_after",
			err = tostring(afterErr),
		}))
		return
	end
	view.handle = handle
end

--------------------------------------------------------------------
-- 对外:窗口关闭 / 停止 / 状态查询
--------------------------------------------------------------------

-- mgr:close(key):窗口关闭。按所处阶段分三种情况处理:
--   a) 正在验证(刚点过)→ 窗口消失就是点击成功的最强证据,记 result_success,
--      不再重复计 closed(同一次处理不能既算成功又算关闭);
--   b) 还在计时(没点过)→ 取消计时器,计 closed,记 info closed_pending;
--   c) 都不在(重复事件/已收尾)→ 只清 done/skipped,不计数。
function M:close(key)
	if key == nil then
		return
	end
	key = tostring(key)

	-- a) 验证阶段关闭:视为成功确认
	local view = self.verifying[key]
	if view ~= nil then
		safeCancel(view.handle)
		self.verifying[key] = nil
		self.counters.resultSuccess = self.counters.resultSuccess + 1
		-- 验证第一轮还没跑就 close 时,attempt 是 0;但"窗口已消失"本身就是
		-- 一次确认,所以对外至少记 1,不出现 attempts=0 这种看起来像没验证过的值
		local attempts = view.attempt or 0
		if attempts < 1 then
			attempts = 1
		end
		self:_log("info", "result_success", {
			key = key,
			action = view.action,
			buttonTitle = view.buttonTitle,
			attempts = attempts,
			reason = "window_closed",
		})
		self.done[key] = nil
		self.skipped[key] = nil
		return
	end

	-- b) 计时阶段关闭:取消计时器,计 closed
	local entry = self.pendingMap[key]
	if entry ~= nil then
		safeCancel(entry.handle)
		self.pendingMap[key] = nil
		self.counters.closed = self.counters.closed + 1
		self:_log("info", "closed_pending", {
			key = key,
			app = entry.snapshot.appName,
			pid = entry.snapshot.pid,
			kind = entry.classification.kind,
		})
		self.done[key] = nil
		self.skipped[key] = nil
		return
	end

	-- c) 没有活跃状态:只清去重/已处理记录,避免重复 filter 事件刷爆 closed
	self.done[key] = nil
	self.skipped[key] = nil
end

-- mgr:stop():配置重载/退出时停止所有计时器并清空运行时状态
function M:stop()
	for _, entry in pairs(self.pendingMap) do
		safeCancel(entry.handle)
	end
	for _, view in pairs(self.verifying) do
		safeCancel(view.handle)
	end

	self.pendingMap = {}
	self.verifying = {}
	self.done = {}
	self.skipped = {}
end

-- mgr:pending() -> { [key] = info, ... }
-- 返回按 key 索引的 map,不是数组:watcher 要 `for key in pairs(...)` 做关闭检测,
-- probe:status 要 `for key, info in pairs(...)` 展示 state。
function M:pending()
	local map = {}
	local now = self:_now()
	local timeout = self:_timeout()

	for key, entry in pairs(self.pendingMap) do
		map[key] = {
			key = key,
			state = "counting",
			app = entry.snapshot.appName,
			pid = entry.snapshot.pid,
			kind = entry.classification.kind,
			action = entry.plan.action,
			buttonTitle = entry.plan.buttonTitle,
			reason = entry.plan.reason,
			fingerprint = entry.fingerprint,
			detectedAt = entry.detectedAt,
			remaining = math.max(0, timeout - (now - entry.detectedAt)),
		}
	end

	return map
end

-- mgr:stats():累计计数 + 当前运行时数量(返回副本,外部改不坏内部状态)
function M:stats()
	local out = {}
	for k, v in pairs(self.counters) do
		out[k] = v
	end

	out.enabled = self.config.enabled ~= false
	out.dryRunMode = self.config.dryRun == true
	out.pending = countKeys(self.pendingMap)
	out.verifying = countKeys(self.verifying)
	out.done = countKeys(self.done)
	out.skipped = countKeys(self.skipped)

	return out
end

return M
