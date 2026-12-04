-- local_config.lua : 仓库默认配置 + 本机覆盖层
--
-- 目的:把「可以共享的默认值」和「某台机器 / 某个人的私有差异」分开。
--
--   仓库里(会提交、可同步到其他机器):  本文件 = 通用默认值
--   本机私有(绝不进仓库):              ~/.hammerspoon/init.local.lua
--
-- 加载规则:
--   init.local.lua 存在且 return 一个 table 时,按深度合并覆盖本文件里的 DEFAULTS;
--   文件不存在 = 完全使用默认值;语法错误 / 返回非 table = 打印告警并退回默认值
--   (本机配置写坏了不会把整个 Hammerspoon 配置带崩)。
--
-- 合并规则:
--   - 数组(如 prefix = {"ctrl","alt"})整表替换,不做元素级合并;
--   - 映射表(如 appKeymap、dialogGuard)逐键合并,可只写要改的那一项;
--   - 其他标量直接覆盖;把某项设为 false 即可关闭(如 appKeymap.p = false)。
--
-- 用法(init.lua):
--   local cfg = require("local_config").load()
--
-- 诊断(Console 里):
--   require("local_config").describe()

local M = {}

--------------------------------------------------------------------
-- 仓库默认值(所有机器通用,改这里会同步到所有机器)
--------------------------------------------------------------------
local DEFAULTS = {
	-- App 切换用的前缀键:prefix + 字母
	prefix = { "ctrl", "alt" },
	-- 通用功能键前缀:mods + T(时间)、mods + Q(退出全部程序)
	mods = { "cmd", "alt", "ctrl" },
	-- HHKB 键位更顺手的一套前缀键:用于截图、退出全部程序
	hhkbMods = { "cmd", "alt", "shift" },

	-- 前缀键 + 字母 -> bundle id。只写需要的键;本机要屏蔽某个键设成 false。
	appKeymap = {
		a = "com.google.antigravity",
		e = "org.gnu.Emacs",
		c = "com.google.Chrome",
		s = "com.apple.Safari", -- Slack: "com.tinyspeck.slackmacgap"
		t = "dev.warp.Warp-Stable", -- iTerm2: "com.googlecode.iterm2"
		f = "com.apple.finder",
		v = "com.microsoft.VSCode",
		w = "com.tencent.xinWeChat",
		n = "com.yinxiang.Mac",
		p = "com.openai.chat",
	},

	-- 配置加载完成时的屏幕提示
	showLoadedAlert = true,

	-- hs.ipc：给终端 `hs -c '...'` / `hs -m` 开本地入口（Mach port）。
	-- 只影响「从 shell 遥控 Hammerspoon」，热键、标题检测等一律不依赖它。
	-- 默认关闭：任何以当前身份运行的进程都能借此在 Hammerspoon 里执行代码
	-- （发按键、读剪贴板），不常用就没必要常开。需要时在 init.local.lua 里
	-- 写 ipc = { enabled = true } 即可（见 init.local.example.lua）。
	ipc = { enabled = false },

	-- 显示时间(AClock):prefix + T,同时把时间写入剪贴板
	clock = { enabled = true },

	-- 输入法自动切换(config.json 里的映射)
	autoime = { enabled = true, debug = true },

	-- 退出所有 GUI 程序:hhkbMods/prefix + Q,带确认弹窗
	quitAll = { enabled = true },

	-- 长按 / 短按检测演示(右侧修饰键)。默认停用。
	longshort = { enabled = false, key = "rightcmd", threshold = 0.5 },

	-- 全屏截图(参数含义见 screenshot.lua 顶部)。未写的字段沿用模块默认值。
	screenshot = { enabled = true },

	-- 无人值守弹窗超时拒绝。交互机器建议 false,无人值守主机改 true。
	dialogGuard = { enabled = false, timeout = 15, debug = false },

	-- 本机额外代码:function(cfg) ... end,在所有内置绑定之后执行
	onLoad = nil,
}

--------------------------------------------------------------------
-- 工具函数
--------------------------------------------------------------------

local function configDir()
	if type(hs) == "table" and hs.configdir then
		return hs.configdir
	end
	return (os.getenv("HOME") or ".") .. "/.hammerspoon"
end

M.localPath = configDir() .. "/init.local.lua"

-- 只含连续整数键的 table 视为数组(空表按映射表处理)
local function isArray(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" then
			return false
		end
		n = n + 1
	end
	return n > 0 and n == #t
end

local function copy(v)
	if type(v) ~= "table" then
		return v
	end
	local t = {}
	for k, val in pairs(v) do
		t[k] = copy(val)
	end
	return t
end

-- 深度合并:数组整表替换,映射逐键合并,标量覆盖
local function merge(base, override)
	local out = copy(base)
	for k, v in pairs(override) do
		if type(v) == "table" and type(out[k]) == "table" and not isArray(v) and not isArray(out[k]) then
			out[k] = merge(out[k], v)
		else
			out[k] = copy(v)
		end
	end
	return out
end

-- 读取本机覆盖文件,返回 overrides / 错误信息
local function loadOverrides(path)
	local f = io.open(path, "r")
	if not f then
		return nil, "文件不存在"
	end
	f:close()

	local chunk, loadErr = loadfile(path)
	if not chunk then
		return nil, "语法错误: " .. tostring(loadErr)
	end

	local ok, res = pcall(chunk)
	if not ok then
		return nil, "执行出错: " .. tostring(res)
	end
	if res == nil then
		return {}, nil -- 空文件视作「无覆盖」
	end
	if type(res) ~= "table" then
		return nil, "必须 return 一个 table,实际是 " .. type(res)
	end
	return res, nil
end

--------------------------------------------------------------------
-- 对外接口
--------------------------------------------------------------------

-- 返回合并后的配置表
function M.load()
	local overrides, err = loadOverrides(M.localPath)
	local cfg = merge(DEFAULTS, overrides or {})

	cfg.__local = {
		path = M.localPath,
		loaded = overrides ~= nil,
		error = err,
	}

	if overrides == nil and err ~= nil and err ~= "文件不存在" then
		print(string.format("[local_config] 本机配置加载失败(%s),已退回仓库默认值: %s", M.localPath, err))
	elseif overrides ~= nil then
		print("[local_config] 已应用本机覆盖: " .. M.localPath)
	end
	return cfg
end

-- 返回仓库默认值的副本(不读本机文件),用于对比 / 排障
function M.defaults()
	return copy(DEFAULTS)
end

function M.describe()
	local cfg = M.load()
	print(string.format("[local_config] 本机覆盖文件: %s (%s)", M.localPath,
		cfg.__local.loaded and "已加载" or ("未加载: " .. (cfg.__local.error or "unknown"))))
	print("  prefix       = " .. table.concat(cfg.prefix, "+"))
	print("  appKeymap    = " .. hs.inspect(cfg.appKeymap))
	for key, enabled in pairs({
		clock = cfg.clock.enabled,
		autoime = cfg.autoime.enabled,
		quitAll = cfg.quitAll.enabled,
		longshort = cfg.longshort.enabled,
		screenshot = cfg.screenshot.enabled,
		dialogGuard = cfg.dialogGuard.enabled,
	}) do
		print(string.format("  %-12s = %s", key, tostring(enabled)))
	end
	return cfg
end

return M
