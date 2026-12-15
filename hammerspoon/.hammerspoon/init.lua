-- 配置来源：local_config.lua = 仓库默认值；本机差异写在 ~/.hammerspoon/init.local.lua
-- （该文件不入库，可逐键覆盖，详见 local_config.lua 顶部与 init.local.example.lua）
local cfg = require("local_config").load()

-- hs.ipc：终端 `hs -c '...'` 遥控 Hammerspoon 的本地入口。默认关闭，
-- 需要的机器 / 临时排查时在 init.local.lua 里写 ipc = { enabled = true }。
if cfg.ipc.enabled then
	require("hs.ipc")
end

local mods = cfg.mods
-- hhkb的键位比较特殊，使用上面的那个mods按起来不爽
local hhkbMods = cfg.hhkbMods

local spoonInstall = hs.loadSpoon("SpoonInstall", true)
if spoonInstall ~= nil then
	spoonInstall:andUse("ModalMgr")
	spoonInstall:andUse("CountDown")
	-- Disable BingDaily for now, it seems does not work well.
	--spoonInstall:andUse("BingDaily")

	if cfg.clock.enabled then
		spoonInstall:andUse("AClock")
		-- 在屏幕上显示时间
		hs.hotkey.bind(mods, "T", function()
			spoon.AClock:toggleShow()
			-- get current time as 2025-08-29T20:54:52+08:00
			local currentTime = os.date("%Y-%m-%d %H:%M:%S")
			-- add to clipboard
			hs.pasteboard.setContents(currentTime)
		end)
	end
end
hs.loadSpoon("Shortcuts", true)
spoon.Shortcuts:init(mods)
spoon.Shortcuts:init(hhkbMods)

if cfg.autoime.enabled then
	hs.loadSpoon("AutoIme", true)
	spoon.AutoIme:init(cfg.autoime.debug)
	spoon.AutoIme:start()

	hs.shutdownCallback = function()
		if spoon.AutoIme ~= nil then
			spoon.AutoIme:stop()
		end
	end
end

------------------------------------------------------------
-- Prefix + letter -> App switch (bundle id)
-- + cycle windows within the same app
------------------------------------------------------------

-- ✅ 前缀键在 local_config.lua 的 prefix 里（本机可用 init.local.lua 覆盖）
--   {"ctrl"}          -- Ctrl + <letter>
--   {"alt"}           -- Option + <letter>
--   {"ctrl", "space"} -- ❌ hs.hotkey 不支持把 space 放在 modifiers 里（见下方说明）
-- 默认 {"ctrl", "alt"}：Ctrl + Alt + 字母（最稳、最通用）
local PREFIX = cfg.prefix

-- 映射：按键 -> bundle id（默认值在 local_config.lua，本机可增删改）
local appKeymap = cfg.appKeymap

local function findApp(bundleID)
	return hs.application.get(bundleID) or hs.application.find(bundleID)
end

local function getCycleableWindows(app)
	if not app then
		return {}
	end

	local wins = app:allWindows() or {}
	local filtered = {}

	for _, w in ipairs(wins) do
		if w and w:isStandard() and w:isVisible() then
			table.insert(filtered, w)
		end
	end

	table.sort(filtered, function(a, b)
		return (a:id() or 0) < (b:id() or 0)
	end)

	return filtered
end

local function nextWindow(windows, currentWin)
	local n = #windows
	if n == 0 then
		return nil
	end
	if n == 1 then
		return windows[1]
	end

	local currentID = currentWin and currentWin:id() or nil
	if not currentID then
		return windows[1]
	end

	local idx = nil
	for i, w in ipairs(windows) do
		if w:id() == currentID then
			idx = i
			break
		end
	end
	if not idx then
		return windows[1]
	end

	local nextIdx = idx + 1
	if nextIdx > n then
		nextIdx = 1
	end
	return windows[nextIdx]
end

local function switchOrCycle(bundleID)
	if not bundleID or bundleID == "" then
		return
	end

	local frontApp = hs.application.frontmostApplication()
	local frontBundle = frontApp and frontApp:bundleID() or nil

	local app = findApp(bundleID)

	-- 未运行：启动并聚焦
	if not app then
		hs.application.launchOrFocusByBundleID(bundleID)
		return
	end

	-- 当前已在目标 app：循环窗口
	if frontBundle == bundleID then
		local wins = getCycleableWindows(app)
		local curWin = hs.window.focusedWindow()
		local w = nextWindow(wins, curWin)

		if w then
			w:focus()
		else
			app:activate(true)
		end
		return
	end

	-- 切到目标 app，并尽量聚焦窗口
	app:activate(true)
	hs.timer.doAfter(0.03, function()
		local a = findApp(bundleID)
		if not a then
			return
		end

		local wins = getCycleableWindows(a)
		if #wins > 0 then
			local mw = a:mainWindow()
			if mw and mw:isStandard() and mw:isVisible() then
				mw:focus()
			else
				wins[1]:focus()
			end
		else
			a:activate(true)
		end
	end)
end

-- 绑定热键：PREFIX + letter（值为 false 的键表示本机禁用）
for key, bundleID in pairs(appKeymap) do
	if type(bundleID) == "string" and bundleID ~= "" then
		hs.hotkey.bind(PREFIX, key, function()
			switchOrCycle(bundleID)
		end)
	end
end

local quitAllApp = function()
	local result = hs.dialog.blockAlert(
		"确认退出所有程序？",
		"这将会尝试退出所有正在运行的应用程序（不包括系统核心进程及 Finder/Hammerspoon）。",
		"确认",
		"取消",
		"warning"
	)

	if result == "确认" then
		local apps = hs.application.runningApplications()
		for _, app in ipairs(apps) do
			local name = app:name()
			local kind = app:kind()
			-- kind == 1 表示在 Dock 中显示的 GUI 应用程序
			if kind == 1 and name and name ~= "Finder" and name ~= "Hammerspoon" then
				app:kill()
			end
		end
	end
end

-- 快捷键 cmd+option+shift+q: 优雅地退出所有运行的 GUI 程序
if cfg.quitAll.enabled then
	hs.hotkey.bind(hhkbMods, "q", quitAllApp)
	hs.hotkey.bind(mods, "q", quitAllApp)
end

if cfg.showLoadedAlert then
	hs.alert.show("App switcher loaded")
end

------------------------------------------------------------
-- 长按/短按检测(实现见同目录 longshort.lua)
-- 【默认停用】需要时把 local_config.lua 里 longshort.enabled 改为 true（或在本机
--   init.local.lua 里写 longshort = { enabled = true }）,再 Reload Config
--   演示键:右 Command(rCmd),不影响打字与其他快捷键:
--     快速点按               -> onPressShort
--     按住超过阈值(默认0.5s) -> onPressLong(达到阈值即刻触发,无需等松手)
--     按住期间当修饰键组合用  -> 自动忽略,不会误判
-- 后续要接入真实功能或新增按键,在下面的 if 块里继续添加绑定即可。
------------------------------------------------------------
if cfg.longshort.enabled then
	local longshort = require("longshort")
	LongShortDemo = longshort.new({
		key = cfg.longshort.key,
		threshold = cfg.longshort.threshold,
		onPressShort = function(ms)
			hs.alert.show(string.format("rCmd 短按 %dms", ms))
		end,
		onPressLong = function()
			hs.alert.show("rCmd 长按")
		end,
	}):start()
end

------------------------------------------------------------
-- 全屏截图 → ~/Downloads/Screenshots/<时间戳>.png
-- 【默认启用】快捷键 ⌘⌥⇧S(沿用 hhkbMods 那套 prefix)
--   实现与参数(保存目录/是否要快门声/提示时长)见同目录 screenshot.lua 顶部,
--   本机可在 init.local.lua 里写 screenshot = { DEST = "..." } 覆盖
------------------------------------------------------------
if cfg.screenshot.enabled then
	local screenshot = require("screenshot")
	for _, field in ipairs({ "MODS", "KEY", "DEST", "SOUND", "ALERT" }) do
		if cfg.screenshot[field] ~= nil then
			screenshot[field] = cfg.screenshot[field]
		end
	end
	screenshot:start()
end

------------------------------------------------------------
-- DialogGuard:无人值守弹窗超时拒绝(独立 Spoon,见 Spoons/DialogGuard.spoon/)
-- 【默认关闭】TCC 权限弹窗 / Gatekeeper 运行确认 / 互联网下载确认弹窗出现后,
--   如果 N 秒(默认 15)内没人处理,自动点击「拒绝 / 取消」,避免后台任务无限期等待。
--   安全边界:绝不点「允许 / 打开 / 仍要打开」;普通应用弹窗、文件选择框、
--   密码框默认不处理;只有确认弹窗已消失才记 success。
--   交互笔记本会手点授权弹窗,开着会被抢先取消,故默认 enabled = false;
--   无人值守主机(如 Mac mini)在 init.local.lua 里写 dialogGuard = { enabled = true }。
--   诊断:Console 里 dialogguard.probe:dump() / dialogguard.status()
--   原理与限制见 Spoon 内 docs/dialog-guard.md
------------------------------------------------------------
local dialogGuard = hs.loadSpoon("DialogGuard")
if dialogGuard then
	dialogGuard:start({
		enabled = cfg.dialogGuard.enabled,
		timeout = cfg.dialogGuard.timeout,
		debug = cfg.dialogGuard.debug,
	})
end


------------------------------------------------------------
-- wifi-mic：已迁入 Rust (wifi-mic-bridge --install 走 LaunchAgent 守护)
-- 详情与配置项在 ~/.config/wifi-mic/config
------------------------------------------------------------
-- pcall(function() require("wifi_mic") end)

------------------------------------------------------------
-- 本机额外代码:init.local.lua 里的 onLoad(cfg) 在所有内置绑定之后执行
------------------------------------------------------------
if type(cfg.onLoad) == "function" then
	local ok, err = pcall(cfg.onLoad, cfg)
	if not ok then
		print("[init.local] onLoad 执行出错: " .. tostring(err))
		hs.alert.show("init.local.lua onLoad 出错,详见 Console")
	end
end
