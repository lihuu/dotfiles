-- longshort.lua : 单键“长按 / 短按”检测模块
--
-- 背景:hs.hotkey 只能在按下瞬间触发,无法感知按住时长。
-- 本模块用一个共享的 hs.eventtap 抓取原始键盘事件来测量按压时长:
--   * 普通按键(字母/F 键等):以首次 keyDown 为起点、keyUp 为终点,
--     并用 keyboardEventAutorepeat 属性过滤系统自动重复的 keyDown。
--   * 修饰键(cmd/alt/ctrl/shift 及其左右两侧):这类键没有 keyUp,
--     改用 flagsChanged 事件配合 rawFlagMasks 位掩码判断按下/抬起
--     (与本仓库 Spoons/LeftRightHotkey.spoon 采用同一思路)。
--
-- 防误触:按住期间只要敲击过其他任意键(典型场景是把右 Cmd 当组合键用),
-- 本次按住被视为“组合操作”,短按/长按回调都不会触发。
--
-- 用法见仓库 hammerspoon/README.md「长按/短按检测」一节。

local log = hs.logger.new("longshort", "info")

local M = {}

local types = hs.eventtap.event.types
local props = hs.eventtap.event.properties
local masks = hs.eventtap.event.rawFlagMasks

local DEFAULT_THRESHOLD = 0.5 -- 秒

--------------------------------------------------------------------
-- 键位定义
--------------------------------------------------------------------

-- 修饰键别名 -> 判定“处于按下状态”所需的 rawFlags 位(左右各一位或两位)
-- 注意同时收录缩写(rcmd)与全称(rightcmd),后者与 hs.keycodes.map 键名一致
local MODIFIER_BITS = {
	lcmd = { masks.deviceLeftCommand },
	leftcmd = { masks.deviceLeftCommand },
	rcmd = { masks.deviceRightCommand },
	rightcmd = { masks.deviceRightCommand },
	cmd = { masks.deviceLeftCommand, masks.deviceRightCommand },
	command = { masks.deviceLeftCommand, masks.deviceRightCommand },
	lalt = { masks.deviceLeftAlternate },
	leftalt = { masks.deviceLeftAlternate },
	ralt = { masks.deviceRightAlternate },
	rightalt = { masks.deviceRightAlternate },
	alt = { masks.deviceLeftAlternate, masks.deviceRightAlternate },
	option = { masks.deviceLeftAlternate, masks.deviceRightAlternate },
	loption = { masks.deviceLeftAlternate },
	roption = { masks.deviceRightAlternate },
	lctrl = { masks.deviceLeftControl },
	leftctrl = { masks.deviceLeftControl },
	rctrl = { masks.deviceRightControl },
	rightctrl = { masks.deviceRightControl },
	ctrl = { masks.deviceLeftControl, masks.deviceRightControl },
	control = { masks.deviceLeftControl, masks.deviceRightControl },
	lshift = { masks.deviceLeftShift },
	leftshift = { masks.deviceLeftShift },
	rshift = { masks.deviceRightShift },
	rightshift = { masks.deviceRightShift },
	shift = { masks.deviceLeftShift, masks.deviceRightShift },
}

-- 把配置中的键名/keycode 解析为内部描述:
--   修饰键 { isModifier = true, mask = <该侧 rawFlags 位或集> }
--   普通键 { isModifier = false, keycode = <数字> }
local function resolveBinding(key)
	if type(key) == "string" then
		local bits = MODIFIER_BITS[key:lower()]
		if bits then
			local union = 0
			for _, m in ipairs(bits) do
				union = union | m
			end
			return { isModifier = true, mask = union }
		end
	end

	local keycode
	if type(key) == "number" then
		keycode = key
	else
		keycode = hs.keycodes.map[tostring(key)]
		if type(keycode) ~= "number" then
			error("longshort: 无法识别的按键名: " .. tostring(key), 3)
		end
	end
	return { isModifier = false, keycode = keycode }
end

--------------------------------------------------------------------
-- 会话管理:每个绑定的“一次按住”就是一个会话
--------------------------------------------------------------------

local registry = {} -- [id] = binding(含解析结果与回调配置)
local sessions = {} -- [id] = { downTime, combo, longFired, timer, lastRaw }
local nextID = 0

local clockNow = function()
	return hs.timer.secondsSinceEpoch()
end

local function cancelTimer(sess)
	if sess.timer then
		sess.timer:stop()
		sess.timer = nil
	end
end

local function startSession(id)
	local b = registry[id]
	local old = sessions[id]
	if old then
		-- 极端情况下丢失 keyUp 后又收到新的按下:作废旧会话避免幽灵触发
		cancelTimer(old)
	end

	local sess = {
		downTime = clockNow(),
		combo = false,
		longFired = false,
		timer = nil,
		lastRaw = nil,
	}
	sessions[id] = sess

	if b.onDown then
		local ok, err = pcall(b.onDown)
		if not ok then log.e("onDown 出错: " .. tostring(err)) end
	end

	if b.fireLongOnThreshold then
		-- 按住达到阈值时立刻触发长按,不必等松手;期间若已变成组合操作则放弃
		sess.timer = hs.timer.doAfter(b.threshold, function()
			local s = sessions[id]
			if s then
				s.timer = nil
				if s.combo then
					return
				end
				s.longFired = true
				log.f("%s 长按(达到 %.2fs 阈值)", b.label, b.threshold)
				b.onPressLong()
			end
		end)
	end
end

local function finishSession(id)
	local b = registry[id]
	local s = sessions[id]
	sessions[id] = nil
	if not s then
		return
	end
	cancelTimer(s)

	if b.onUp then
		local ok, err = pcall(b.onUp)
		if not ok then log.e("onUp 出错: " .. tostring(err)) end
	end

	local ms = math.floor((clockNow() - s.downTime) * 1000 + 0.5)
	if s.combo then
		log.f("%s 作为组合键使用(%dms),忽略", b.label, ms)
		return
	end
	if s.longFired then
		-- 长按已在达到阈值时触发过,松手不再重复触发
		return
	end
	if ms >= b.threshold * 1000 then
		log.f("%s 长按 %dms", b.label, ms)
		if b.onPressLong then b.onPressLong() end
	else
		log.f("%s 短按 %dms", b.label, ms)
		if b.onPressShort then b.onPressShort(ms) end
	end
end

--------------------------------------------------------------------
-- 共享 eventtap
--------------------------------------------------------------------

local tap = nil
local watchdog = nil

local function ensureTapStopped()
	if tap then
		tap:stop()
		tap = nil
	end
	if watchdog then
		watchdog:stop()
		watchdog = nil
	end
end

local function ensureTapStarted()
	if tap and tap:isEnabled() then
		return
	end
	if tap then
		tap:start()
		return
	end

	tap = hs.eventtap.new({ types.keyDown, types.keyUp, types.flagsChanged }, function(ev)
		local t = ev:getType()
		if t == types.flagsChanged then
			local raw = ev:getRawEventData().CGEventData.flags
			for id, b in pairs(registry) do
				local s = sessions[id]
				if b.isModifier then
					local targetPressed = (raw & b.mask) ~= 0
					if s then
						-- 目标仍被按住时的其他标志位变化(例如又按了 Shift)也属于组合操作
						local changed = raw ~ (s.lastRaw or raw)
						if (changed & ~b.mask) ~= 0 then
							s.combo = true
						end
						s.lastRaw = raw
						if not targetPressed then
							finishSession(id)
						end
					elseif targetPressed then
						startSession(id)
						sessions[id].lastRaw = raw
					end
				elseif s then
					-- 普通按键按住期间出现任何修饰键变化 => 视为组合操作
					s.combo = true
				end
			end
			return false
		end

		-- ---- keyDown / keyUp ----
		local isKeyDown = (t == types.keyDown)
		local isRepeat = isKeyDown and ((ev:getProperty(props.keyboardEventAutorepeat) or 0) ~= 0)
		local deleteEvent = false
		local code = ev:getKeyCode()

		for id, b in pairs(registry) do
			local s = sessions[id]
			if b.isModifier or code ~= b.keycode then
				-- 其他任何真实按键按下,都会让“正在按住的键”失去单击语义
				if isKeyDown and not isRepeat and s then
					s.combo = true
				end
			elseif isKeyDown then
				if s then
					if isRepeat then
						-- 系统自动重复:不参与计时,仅按配置决定是否拦截
						if b.suppress then
							deleteEvent = true
						end
					else
						-- 异常情况(丢失 keyUp 后又收到非重复按下):作废旧会话重新计时
						startSession(id)
						if b.suppress then
							deleteEvent = true
						end
					end
				else
					startSession(id)
					if b.suppress then
						deleteEvent = true
					end
				end
			else
				finishSession(id)
			end
		end
		return deleteEvent
	end)
	tap:start()

	-- macOS 在系统繁忙时可能整体停用 eventtap,定期检查并自动恢复
	watchdog = hs.timer.doEvery(5, function()
		if tap and not tap:isEnabled() then
			log.w("eventtap 被系统停用,自动恢复并清理残留会话")
			for _, s in pairs(sessions) do
				cancelTimer(s)
			end
			sessions = {}
			tap:start()
		end
	end)
end

--------------------------------------------------------------------
-- 公共接口
--------------------------------------------------------------------

--- 新建一个长短按检测绑定,cfg 可用字段:
---   key                 string|number  必填;键名(hs.keycodes.map,如 "rightcmd"、"f")
---                                      或原始 keycode 数字。修饰键支持别名:
---                                      lcmd/rcmd/cmd/command/lalt/ralt/alt/option/
---                                      lctrl/rctrl/ctrl/control/lshift/rshift/shift
---   threshold           number   长按阈值(秒),默认 0.5
---   fireLongOnThreshold boolean  按住达到阈值时立即触发长按回调(不必等松手),默认 true;
---                                设为 false 则短按/长按都在松手时才判定
---   suppress            boolean  是否拦截目标按键的原始事件(仅普通按键有效),默认 false
---   onPressShort        function(ms)  必填;短按回调,ms 为实测按压毫秒数
---   onPressLong         function()    必填;长按回调
---
--- 返回 { start = ..., stop = ... };不需要时应调用 stop() 注销。
function M.new(cfg)
	assert(type(cfg) == "table", "longshort.new: 需要传入配置表")
	assert(cfg.key ~= nil, "longshort.new: 缺少 key 配置")
	local hasAny = type(cfg.onPressShort) == "function" or type(cfg.onPressLong) == "function"
		or type(cfg.onDown) == "function" or type(cfg.onUp) == "function"
	assert(hasAny, "longshort.new: onPressShort/onPressLong/onDown/onUp 至少要给一个")

	local threshold = tonumber(cfg.threshold) or DEFAULT_THRESHOLD
	assert(threshold > 0, "longshort.new: threshold 必须大于 0")

	local binding = resolveBinding(cfg.key)
	binding.label = tostring(cfg.key)
	binding.threshold = threshold
	-- suppress 只对有 keyUp 的普通按键有意义,修饰键恒为透传
	binding.suppress = (cfg.suppress == true) and not binding.isModifier
	binding.fireLongOnThreshold = (cfg.fireLongOnThreshold ~= false)
		and (type(cfg.onPressLong) == "function")
	binding.onPressShort = cfg.onPressShort
	binding.onPressLong = cfg.onPressLong
	binding.onDown = cfg.onDown -- 按下立刻触发（按住说话用）
	binding.onUp = cfg.onUp     -- 松开立刻触发（按住说话用）

	nextID = nextID + 1
	local id = "binding_" .. nextID
	registry[id] = binding
	sessions[id] = nil

	local bindingObj = {
		id = id,
		key = binding.label,
		isModifier = binding.isModifier,
		threshold = binding.threshold,

		start = function(self)
			ensureTapStarted()
			log.f("已启用:%s(threshold=%.2fs)", binding.label, threshold)
			return self
		end,

		stop = function(self)
			if sessions[id] then
				cancelTimer(sessions[id])
				sessions[id] = nil
			end
			registry[id] = nil
			if next(registry) == nil then
				ensureTapStopped()
			end
			log.f("已停用:%s", binding.label)
			return self
		end,
	}
	return bindingObj
end

return M
