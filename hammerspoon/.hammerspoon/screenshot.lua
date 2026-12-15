-- screenshot.lua : 全屏截图 → ~/Downloads/Screenshots/<时间戳>.png
--
-- 背景:系统自带的 ⌘⇧3/4/5 只能存桌面(或写剪贴板),文件名还带"截屏"中文前缀,
-- 与命令行产出的文件混在一起不好排序、不好检索。本模块把全屏截图固定落到
-- Downloads 下的专用目录,文件名用可排序时间戳(同秒连按自动加 -2/-3)。
--
-- 触发键沿用 init.lua 里 hhkbMods 那套 prefix(⌘⌥⇧),HHKB 上单手可达。
-- 只做全屏,不做交互选区(⌘⌥⇧F 留给别的用途)。
--
-- 权限:Hammerspoon 需要 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 授权;
-- 缺权限时 screencapture 会失败,本模块重试一次后弹提示,细节见 Hammerspoon 控制台。
--
-- 加载方式见 ~/.hammerspoon/init.lua 末尾。

local log = hs.logger.new("screenshot", "info")

local M = {}

--------------------------------------------------------------------
-- 配置(只改这一段,不用动下面的逻辑)
--------------------------------------------------------------------

M.MODS  = { "cmd", "alt", "shift" }                     -- 与 init.lua 的 hhkbMods 一致
M.KEY   = "S"                                          -- 大写无所谓:hs.hotkey 会先 lower 再查表
M.DEST  = os.getenv("HOME") .. "/Downloads/Screenshots" -- 保存目录(不存在自动创建)
M.SOUND = false                                        -- true = 保留系统快门声
M.ALERT = 3                                            -- 成功提示停留秒数;0 = 不提示

--------------------------------------------------------------------
-- 工具函数
--------------------------------------------------------------------

-- 递归建目录:hs.fs.mkdir 只能建一级,所以按 "/" 逐段拼着建
local function ensureDir(dir)
	if hs.fs.attributes(dir, "mode") == "directory" then return true end

	local path = dir:sub(1, 1) == "/" and "" or "."
	for seg in dir:gmatch("[^/]+") do
		path = path .. "/" .. seg
		local mode = hs.fs.attributes(path, "mode")
		if mode == nil then
			local ok, err = hs.fs.mkdir(path)
			if not ok then
				log.ef("建目录失败:%s (%s)", path, tostring(err))
				return false, string.format("无法创建 %s", path)
			end
		elseif mode ~= "directory" then
			return false, string.format("%s 已存在但不是目录", path)
		end
	end
	return true
end

-- 2026-10-12_15-32-45(定长字段,按文件名排序即按时间排序)
local function timestamp()
	local t = os.date("*t")
	return string.format("%04d-%02d-%02d_%02d-%02d-%02d",
		t.year, t.month, t.day, t.hour, t.min, t.sec)
end

-- 同一秒内连按:xxx.png → xxx-2.png → xxx-3.png
local function uniquePath(base)
	local path, n = base .. ".png", 1
	while hs.fs.attributes(path) do
		n = n + 1
		path = string.format("%s-%d.png", base, n)
	end
	return path
end

-- 跑一次 screencapture;返回 成功?, 文件字节数 or 退出码
-- 用同步的 hs.execute:全屏 4K 约 0.3s,比 hs.task 少一层回调状态
local function shoot(path)
	local cmd = string.format("/usr/sbin/screencapture %s%q", M.SOUND and "" or "-x ", path)
	local _, _, _, rc = hs.execute(cmd)
	local size = hs.fs.attributes(path, "size")
	if rc == 0 and size and size > 0 then
		return true, size
	end
	return false, (size == 0) and "0 字节" or ("退出码 " .. tostring(rc))
end

--------------------------------------------------------------------
-- 截图
--------------------------------------------------------------------

local function capture()
	local ok, err = ensureDir(M.DEST)
	if not ok then
		hs.alert.show("📸 截图失败:" .. err, 4)
		return
	end

	local path = uniquePath(M.DEST .. "/" .. timestamp())

	-- 首次调用(权限刚授予/进程刚启动)偶尔会空手而归,重试一次;
	-- 真没屏幕录制权限时两次都会失败,一样会走到下面的提示
	local shot, info = shoot(path)
	if not shot then
		hs.timer.usleep(400000)
		shot, info = shoot(path)
	end

	if not shot then
		if hs.fs.attributes(path, "size") == 0 then os.remove(path) end -- 不留 0 字节垃圾
		log.ef("截图失败(%s):%s", tostring(info), path)
		hs.alert.show("📸 截图失败(" .. tostring(info) .. "),细节见 Hammerspoon 控制台", 4)
		return
	end

	log.i("已保存 %s (%.1f KB)", path, info / 1024)
	if M.ALERT > 0 then
		hs.alert.show("📸 " .. path:match("[^/]+$"), M.ALERT)
	end
end

--------------------------------------------------------------------
-- 对外接口
--------------------------------------------------------------------

function M:start()
	if self.hotkey then self:stop() end
	self.hotkey = hs.hotkey.bind(self.MODS, self.KEY, capture)
	log.f("已绑定 %s+%s → %s", table.concat(self.MODS, "+"), self.KEY, self.DEST)
	return self
end

function M:stop()
	if self.hotkey then
		self.hotkey:delete()
		self.hotkey = nil
	end
	return self
end

return M
