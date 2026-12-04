-- wifi_mic.lua —— Mac 端守护与预开控制
--
-- 架构：
--   手机 App（当麦克风）→ UDP 19876 → wifi-mic-bridge（写虚拟声卡 + 内置 CoreAudio 录音监听发 SET ON/OFF）
--   Hammerspoon：守护 bridge；按右 Option 时预开（写 prewarm 时间戳文件）
--
-- 改完 CONFIG 后重启 Hammerspoon 生效（killall Hammerspoon; open -a Hammerspoon）。

local M = {}

local CONFIG = {
	-- 手机地址。留 nil = 自动从桥接器学出来的状态文件里读。
	phone_ip = nil,
	control_port = 19877,
	-- true = 监听指定修饰键（如右 Option / 右 Command）独立按压抬起时预开麦；
	--        关麦完全交给 micwatch 按系统真实录音状态自动关。
	-- false = 不监听键盘，只靠 micwatch 检测到录音时开/关。
	prewarm_on_key = true,
	keys = { "ralt" },
	-- 默认隐藏菜单栏图标（用户反馈图标切换有延迟且看着难受）。
	-- 需要解 bug 时改成 true，或在控制台执行：require("wifi_mic").showMenu(true)
	show_menubar = false,
	-- 调试日志开关：默认 false（只记启动/IP 变更/告警错误，不刷按键和心跳）。
	debug_log = false,
	-- 桥接器是否开启每 2 秒一次的统计日志（--verbose）。
	verbose_bridge = false,
	-- 仓库路径，其他路径都从它推导。
	repo_path = os.getenv("HOME") .. "/git/wifi-mic",
	supervise_bridge = true,
	bridge_log = "/tmp/wifi-mic-bridge.log",
	-- 写哪块虚拟声卡。nil = 自动挑（BlackHole 2ch → MiRemoteV 2ch）。
	-- 多块虚拟声卡时建议写死，避免挑到输入法不读的那块。
	device = nil,
}

-- 路径全部从 repo_path 推导
CONFIG.bridge_path = CONFIG.repo_path .. "/bridge/target/release/wifi-mic-bridge"

-- 修饰键的原始设备位（通用 cmd=0x100000 / alt=0x80000 不能用来判左右）
local KEY_MASKS = {
	ralt = 0x40, -- deviceRightAlternate
	rightalt = 0x40,
	rightcmd = 0x10, -- deviceRightCommand
}

local log = (hs and hs.logger) and hs.logger.new("wifi_mic", "info") or {
	i = function() end,
	w = function() end,
	e = function() end,
}
local function dlog(msg)
	if CONFIG.debug_log then log.i(msg) end
end

local udp = nil
local task = nil
local menubar = nil
local tap = nil
local lastPrewarm = 0
local keyStates = {}
local streaming = false
local PREWARM_PATH = "/tmp/wifi-mic-prewarm"

-- ------------------------------------------------------------------ 控制面

-- 学到的手机地址落盘。桥接器重启 + 手机正在推流时（此时手机不广播 DISCOVER），
-- 状态文件要等手机先开口才有，而我们要 IP 才能开口 —— 死锁。
-- 缓存一份就断了这个环：上次学到什么，这次直接从它开始。
local IP_CACHE = os.getenv("HOME") .. "/.config/wifi-mic/last-ip"

local function savePhoneIp(ip)
	if not ip or ip == "" then return end
	hs.execute(string.format("mkdir -p %q && printf '%%s' %q > %q",
		os.getenv("HOME") .. "/.config/wifi-mic", ip, IP_CACHE))
end

local function loadPhoneIp()
	local f = io.open(IP_CACHE, "r")
	if not f then return nil end
	local ip = (f:read("*l") or ""):gsub("%s", "")
	f:close()
	if ip == "" then return nil end
	return ip
end

local function initUdp()
	local ok, sock = pcall(require, "hs.socket")
	if ok and type(sock) == "table" and sock.udp then
		udp = sock.udp.new()
		if udp then
			-- ⚠️ 关键：不 listen 的话 send() 会「成功返回、包被静默丢弃」。
			-- 这是"按键有时候管用有时候没反应"的根因（2026-11-23 实测）。
			local bound, err = udp:listen(0)
			if bound then
				dlog("控制通道：hs.socket.udp " .. tostring(bound))
				return
			end
			log.e("udp listen 失败：" .. tostring(err))
			udp = nil
		end
	end
	log.w("hs.socket 不可用，回落到 nc")
end

local function send(msg)
	local dest = CONFIG.phone_ip
	local guessed = false
	if not dest or dest == "" then
		dest = "255.255.255.255"
		guessed = true
	end
	if udp then
		udp:send(msg, dest, CONFIG.control_port)
	else
		hs.execute(string.format(
			"echo -n %s | /usr/bin/nc -u -w1 %s %d",
			msg, dest, CONFIG.control_port))
	end
	dlog("→ " .. msg .. (guessed and "（广播找手机）" or ""))
end

local function setStreaming(on)
	streaming = on
	if menubar then menubar:setTitle(on and "🎤" or "🔇") end
end

-- ---------------------------------------------------------------- 状态同步
-- 桥接器把收到的 ON/OFF 短包写进状态文件，这里定时读 —— 不依赖 hs.socket 收包回调。
local STATE_PATH = "/tmp/wifi-mic-state"
local tickCount = 0
-- ⚠️ 必须存住 timer 引用，防止被 GC 回收后静默停止。
local stateTimer, heartbeatTimer = nil, nil
local known = false

function M.parseStateLine(raw)
	if type(raw) ~= "string" then return nil, nil end
	local name, ip = raw:match("^(%S+)%s*(%S*)")
	if not name then return nil, nil end
	name = name:upper()
	if name ~= "ON" and name ~= "OFF" then return nil, nil end
	if ip == "" then ip = nil end
	return name, ip
end

function M.createKeyTracker(watchKeys, onTrigger)
	local watched = {}
	local states = {}
	for _, k in ipairs(watchKeys or {}) do
		local mask = KEY_MASKS[k]
		if mask then
			table.insert(watched, { name = k, mask = mask })
			states[k] = { down = false, cancel = false }
		end
	end

	return {
		watched = watched,
		onKeyDown = function()
			for _, st in pairs(states) do
				if st.down then st.cancel = true end
			end
		end,
		onFlagsChanged = function(rawFlags)
			local raw = rawFlags or 0
			for _, item in ipairs(watched) do
				local st = states[item.name]
				local down = (raw & item.mask) ~= 0
				if down ~= st.down then
					st.down = down
					if down then
						st.cancel = false
					elseif not st.cancel then
						onTrigger(item.name)
					end
				end
			end
		end,
	}
end

local function initStateWatcher()
	stateTimer = hs.timer.doEvery(0.3, function()
		local ok, err = pcall(function()
			tickCount = tickCount + 1
			local f = io.open(STATE_PATH, "r")
			if not f then return end
			local raw = f:read("*l") or ""
			f:close()
			local name, ip = M.parseStateLine(raw)
			if not name then return end
			if ip and ip ~= CONFIG.phone_ip then
				CONFIG.phone_ip = ip
				savePhoneIp(ip)
				log.i("手机地址：" .. ip)
			end

			local on = (name == "ON")
			if on ~= streaming or not known then
				known = true
				dlog(on and "ACK：正在收音" or "ACK：已停止")
				setStreaming(on)
			end
		end)
		if not ok then log.e("轮询出错（已忽略，继续跑）：" .. tostring(err)) end
	end)
end

local function startBridge()
	if not CONFIG.supervise_bridge then return end
	if task then return end
	if not hs.fs.attributes(CONFIG.bridge_path) then
		log.e("找不到桥接器：" .. CONFIG.bridge_path .. "（先 cargo build --release）")
		return
	end
	local args = {}
	if CONFIG.verbose_bridge then
		table.insert(args, "--verbose")
	end
	if CONFIG.device then
		table.insert(args, "--device")
		table.insert(args, CONFIG.device)
	end
	-- 每个参数单独加引号，防止 "MiRemoteV 2ch" 这类含空格设备名被拆开。
	local parts = { string.format("%q", CONFIG.bridge_path) }
	for _, a in ipairs(args) do parts[#parts + 1] = string.format("%q", a) end
	local cmd = string.format("exec %s 2>%q", table.concat(parts, " "), CONFIG.bridge_log)
	local startedAt = os.time()
	task = hs.task.new("/bin/sh", function(code)
		log.w("桥接器退出，code=" .. tostring(code))
		task = nil
		if code ~= 0 and (os.time() - startedAt) <= 3 then
			hs.alert.show("桥接器启动失败(code " .. tostring(code) .. ")，看 " .. CONFIG.bridge_log, 3)
		end
	end, { "-c", cmd })
	task:start()
	dlog("桥接器已拉起，日志 " .. CONFIG.bridge_log)
end

local function stopBridge()
	if task then task:terminate(); task = nil end
end

-- ------------------------------------------------------------------ 预开

function M.prewarm()
	local now = hs.timer.secondsSinceEpoch()
	if now - lastPrewarm < 0.25 then return end -- 防抖
	lastPrewarm = now

	-- 写时间戳文件通知 micwatch 提前发 SET ON；关麦仍由 micwatch 按真实录音状态决定。
	local f = io.open(PREWARM_PATH, "w")
	if f then
		f:write(tostring(now))
		f:close()
	else
		hs.execute("/usr/bin/touch " .. PREWARM_PATH)
	end
end

M.toggle = M.prewarm

-- ------------------------------------------------------------------ 菜单栏（默认隐藏，解 bug 时可按需打开）

local function lastBridgeLine()
	local f = io.open(CONFIG.bridge_log, "r")
	if not f then return "日志还没生成" end
	local keep = nil
	for line in f:lines() do
		if line:find("包 %d+") then keep = line end
	end
	f:close()
	if not keep then return "无统计（verbose_bridge=false）" end
	local pk = keep:match("包 (%d+)")
	local lost = keep:match("丢 (%d+)")
	local under = keep:match("欠载 (%d+)")
	local rms = keep:match("rms (%-?[%d%.]+dBFS)")
	return string.format("包 %s · 丢 %s · 欠载 %s · %s", tostring(pk), tostring(lost), tostring(under), tostring(rms))
end

local function destroyMenu()
	if menubar then
		menubar:delete()
		menubar = nil
	end
end

local function buildMenu()
	if not CONFIG.show_menubar then
		destroyMenu()
		return
	end
	if menubar then
		menubar:setTitle(streaming and "🎤" or "🔇")
		return
	end
	menubar = hs.menubar.new()
	menubar:setTitle(streaming and "🎤" or "🔇")
	menubar:setMenu(function()
		local items = {
			{ title = (streaming and "手机：正在推流" or "手机：没在推流"), disabled = true },
			{ title = "  " .. lastBridgeLine(), disabled = true },
			{ title = "-" },
			{ title = "发送 SET ON（测试开麦）", fn = function() send("SET ON") end },
			{ title = "发送 SET OFF（测试关麦）", fn = function() send("SET OFF") end },
			{ title = "请求 STATUS", fn = function() send("STATUS") end },
			{ title = "重启桥接器", fn = function()
				hs.execute("/usr/bin/pkill -f 'wifi-mic-bridge' 2>/dev/null")
				stopBridge()
				hs.timer.doAfter(0.5, startBridge)
			end },
			{ title = "隐藏此图标", fn = function() M.showMenu(false) end },
			{ title = "-" },
			{ title = "手机 " .. tostring(CONFIG.phone_ip), disabled = true },
		}
		return items
	end)
end

function M.showMenu(enable)
	CONFIG.show_menubar = (enable ~= false)
	buildMenu()
	return CONFIG.show_menubar
end

-- ------------------------------------------------------------------ 启动

function M.start()
	initUdp()
	if not CONFIG.phone_ip or CONFIG.phone_ip == "" then
		local cached = loadPhoneIp()
		if cached then
			CONFIG.phone_ip = cached
			dlog("用上次的手机地址：" .. cached)
		end
	end
	buildMenu()
	hs.execute("/usr/bin/pkill -f 'wifi-mic-bridge' 2>/dev/null")
	hs.timer.doAfter(0.3, startBridge)

	if CONFIG.prewarm_on_key then
		local watchKeys = CONFIG.keys or (CONFIG.key and { CONFIG.key } or {})
		for _, k in ipairs(watchKeys) do
			if not KEY_MASKS[k] then
				log.e("CONFIG.keys 不认识：" .. tostring(k) .. "（可用 ralt / rightcmd）")
			end
		end
		local tracker = M.createKeyTracker(watchKeys, function(name)
			dlog("预开：" .. name)
			M.prewarm()
		end)
		if #tracker.watched > 0 then
			tap = hs.eventtap.new({
				hs.eventtap.event.types.flagsChanged,
				hs.eventtap.event.types.keyDown,
			}, function(ev)
				-- 按住任意监听修饰键期间按了别的键 = 组合键，本次不算"要说话"
				if ev:getType() == hs.eventtap.event.types.keyDown then
					tracker.onKeyDown()
					return false
				end
				local data = ev:getRawEventData()
				local raw = (data and data.CGEventData and data.CGEventData.flags) or 0
				tracker.onFlagsChanged(raw)
				return false
			end)
			tap:start()
		end
	end

	initStateWatcher()
	hs.timer.doAfter(0.8, function() send("STATUS") end)

	-- 心跳仅用于保持状态/IP 同步，不再补发 SET ON（避免和 micwatch 的 SET OFF 打架）
	heartbeatTimer = hs.timer.doEvery(10, function()
		send("STATUS")
	end)

	log.i("wifi-mic 已启动" .. (CONFIG.show_menubar and "（菜单栏调试图标已开启）" or "（无菜单栏图标）"))
end

function M.stop()
	if tap then tap:stop(); tap = nil end
	if stateTimer then stateTimer:stop(); stateTimer = nil end
	if heartbeatTimer then heartbeatTimer:stop(); heartbeatTimer = nil end
	stopBridge()
	destroyMenu()
end

M.send = send

if hs and not _G.WIFI_MIC_NO_AUTOSTART then
	M.start()
end

--- 调试用：查看内部认定的状态（`hs -c 'hs.inspect(require("wifi_mic").debug())'`）
function M.debug()
	local raw = ""
	local f = io.open(STATE_PATH, "r")
	if f then raw = f:read("*l") or ""; f:close() end
	return {
		streaming = streaming,
		state_file = raw,
		phone_ip = tostring(CONFIG.phone_ip),
		show_menubar = CONFIG.show_menubar,
		has_menubar = menubar ~= nil,
		keys = CONFIG.keys,
		tap_enabled = tap ~= nil,
		ticks = tickCount,
	}
end

return M
