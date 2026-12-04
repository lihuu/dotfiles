-- dialogguard/log.lua : DialogGuard 日志
--
-- 背景:无人值守场景下,弹窗处理后必须能复盘「什么时候、哪个 App、什么类型、
-- 等了多久、点了什么、结果如何」。Hammerspoon 的 hs.logger 会写到控制台
-- (Console.app 里按 category 过滤也能看到),但它不支持 printf 风格,也不
-- 保留历史记录,所以这里做两件事:
--   1. 统一成 `[时:分:秒] 事件 key=value ...` 的一行式格式,先由 Console 输出;
--   2. 在内存里保留最近 N 条,供 probe/status 随时查看最近处理过什么。
--
-- 约定:manager 只发结构化事件(level + event + detail 表),格式化在这一层做,
-- 这样纯逻辑层可单测、不依赖 hs.logger。

local M = {}

-- 常用字段的展示顺序(其余字段按字母序追加,保证同一事件输出稳定)
local FIELD_ORDER = {
	"app", "pid", "type", "kind", "action", "button", "buttonTitle",
	"timeout", "wait", "elapsed", "attempt", "attempts", "result",
	"reason", "key", "fingerprint", "time", "err",
}

local function formatDetail(detail)
	if type(detail) ~= "table" then
		return detail == nil and "" or tostring(detail)
	end

	local seen, parts = {}, {}
	for _, k in ipairs(FIELD_ORDER) do
		local v = detail[k]
		if v ~= nil then
			seen[k] = true
			parts[#parts + 1] = string.format("%s=%s", k, tostring(v))
		end
	end

	local rest = {}
	for k in pairs(detail) do
		if not seen[k] then
			rest[#rest + 1] = k
		end
	end
	table.sort(rest)
	for _, k in ipairs(rest) do
		parts[#parts + 1] = string.format("%s=%s", k, tostring(detail[k]))
	end

	return table.concat(parts, " ")
end

-- opts:
--   name     : hs.logger 分类名,默认 "DialogGuard"
--   debug    : 是否输出 debug 级事件(默认 false)
--   capacity : 内存环形缓冲条数,默认 200
--   file     : 追加写入的日志文件路径(默认 nil,只进 Hammerspoon Console);
--              无人值守机器建议开启,方便事后 grep,例如
--              ~/Library/Logs/DialogGuard.log
function M.new(opts)
	opts = opts or {}

	local name = opts.name or "DialogGuard"
	local capacity = opts.capacity or 200
	local debugOn = opts.debug and true or false
	local logger = hs.logger.new(name, debugOn and "debug" or "info")

	local ring = {}
	local count = 0
	local api = {}

	-- 追加一行到日志文件。失败静默(日志本身不能把主流程搞挂)。
	local function append(line)
		if not opts.file or opts.file == "" then
			return
		end
		local path = opts.file
		if path:sub(1, 1) == "~" then
			path = (os.getenv("HOME") or "") .. path:sub(2)
		end
		local fh = io.open(path, "a")
		if not fh then
			return
		end
		fh:write(string.format("%s %s\n", os.date("%Y-%m-%d %H:%M:%S"), line))
		fh:close()
	end

	-- 事件入口:level = "debug" | "info" | "warn" | "error"
	function api:event(level, event, detail)
		local text = formatDetail(detail)
		local line = string.format("[%s] %s%s", os.date("%H:%M:%S"), event, text == "" and "" or (" " .. text))

		if level == "debug" then
			logger:d(line)
		elseif level == "warn" then
			logger:w(line)
		elseif level == "error" then
			logger:e(line)
		else
			logger:i(line)
		end

		-- debug 级只进内存环形缓冲,默认不落盘(需要排障时把 config.debug 打开)
		if level ~= "debug" or debugOn then
			append(line)
		end

		count = count + 1
		ring[count] = { at = os.time(), level = level, event = event, text = line }
		if count > capacity then
			table.remove(ring, 1)
			count = count - 1
		end

		return line
	end

	-- 最近 n 条(默认全部)
	function api:recent(n)
		local out = {}
		local from = math.max(1, count - (n or count) + 1)
		for i = from, count do
			out[#out + 1] = ring[i].text
		end
		return out
	end

	function api:clear()
		ring = {}
		count = 0
	end

	function api:setDebug(on)
		logger:setLogLevel(on and "debug" or "info")
	end

	-- 便于 manager 直接当 log 依赖使用
	api.log = function(level, event, detail)
		return api:event(level, event, detail)
	end

	return api
end

-- 无 hs 环境下的兜底(纯 Lua 单测/语法检查时 require 本文件不会崩)
if type(hs) ~= "table" then
	M.new = function()
		local api = {}
		function api:event(level, event, detail)
			local line = string.format("[%s] %s %s", os.date("%H:%M:%S"), event, type(detail) == "table" and formatDetail(detail) or tostring(detail))
			if os.getenv("DIALOGGUARD_TEST") == "1" then
				print(line)
			end
			return line
		end
		function api:recent() return {} end
		function api:clear() end
		function api:setDebug() end
		api.log = function(level, event, detail) return api:event(level, event, detail) end
		return api
	end
end

return M
