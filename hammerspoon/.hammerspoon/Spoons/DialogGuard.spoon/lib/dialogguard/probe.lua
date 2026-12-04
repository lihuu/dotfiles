-- dialogguard/probe.lua : 第一阶段可行性/现场诊断工具
--
-- 用法(Hammerspoon Console):
--   dialogguard.probe:windows()      -- 当前所有窗口 + 是否弹窗
--   dialogguard.probe:dump()         -- 弹窗快照 + 分类结果 + 拟执行动作
--   dialogguard.probe:tree()         -- 弹窗 AX 元素树(深度默认 6)
--   dialogguard.probe:status()       -- 运行状态 / 待处理计时器 / 最近日志
--
-- 这些函数只读,不会点击任何按钮。第一阶段验证 TCC / Gatekeeper 弹窗
-- 能否被识别、按钮能否被定位,都应该先用 dump/tree 看清楚再谈自动处理。

local M = {}

local function attr(el, name)
	if not el then
		return nil
	end
	local ok, value = pcall(function()
		return el:attributeValue(name)
	end)
	if ok then
		return value
	end
	return nil
end

local function quote(value)
	if value == nil then
		return "nil"
	end
	if type(value) == "table" then
		return "<table>"
	end
	return string.format("%q", tostring(value))
end

-- opts:
--   manager  : manager 实例(可选,status 用)
--   config   : 配置表
--   classify : classify.classify 函数
--   decide   : policy.decide 函数
--   watcher  : watcher 实例(可选)
function M.new(opts)
	opts = opts or {}
	local P = {}

	-- 列出所有窗口;弹窗打 * 号。用于确认「某个弹窗到底属不属于普通窗口」
	function P:windows()
		local lines = { "== all windows ==" }
		for _, win in ipairs(hs.window.allWindows()) do
			local app = win:application()
			lines[#lines + 1] = string.format("%s id=%s pid=%s app=%s role=%s subrole=%s title=%s",
				require("dialogguard.ax").isDialogWindow(win) and "*" or " ",
				tostring(win:id()),
				tostring(app and app:pid()),
				tostring(app and app:name()),
				tostring(win:role()),
				tostring(win:subrole()),
				quote(win:title()))
		end
		local text = table.concat(lines, "\n")
		print(text)
		return text
	end

	-- 诊断一个弹窗:窗口属性、文本、按钮、分类、拟执行动作
	function P:_describe(snapshot)
		local lines = {}
		lines[#lines + 1] = string.format("key=%s pid=%s app=%s bundle=%s", snapshot.key,
			tostring(snapshot.pid), tostring(snapshot.appName), tostring(snapshot.bundleID))
		lines[#lines + 1] = string.format("  role=%s subrole=%s desc=%s title=%s",
			tostring(snapshot.role), tostring(snapshot.subrole), quote(snapshot.desc), quote(snapshot.title))
		lines[#lines + 1] = string.format("  fingerprint=%s capturedAt=%s", tostring(snapshot.fingerprint),
			tostring(snapshot.capturedAt))

		for i, text in ipairs(snapshot.texts) do
			lines[#lines + 1] = string.format("  text[%d]=%s", i, quote(text))
		end

		for i, button in ipairs(snapshot.buttons) do
			lines[#lines + 1] = string.format("  button[%d] title=%s id=%s enabled=%s", i,
				quote(button.title), quote(button.identifier), tostring(button.enabled))
		end

		local classification = opts.classify and opts.classify(snapshot) or nil
		if classification then
			lines[#lines + 1] = string.format("  classify=%s evidence=%s", tostring(classification.kind),
				table.concat(classification.evidence or {}, ","))
		end

		local plan = nil
		if classification and opts.decide then
			plan = opts.decide(snapshot, classification)
			lines[#lines + 1] = string.format("  planned_action=%s button=%s reason=%s",
				tostring(plan.action), quote(plan.buttonTitle), tostring(plan.reason or ""))
		end

		return table.concat(lines, "\n"), classification, plan
	end

	-- 当前所有弹窗的快照 + 判定结果(只读)
	function P:dump()
		local ax = require("dialogguard.ax")
		local lines = { "== dialog windows ==" }
		local count = 0
		for _, win in ipairs(ax.dialogWindows()) do
			local snapshot = ax.snapshot(win)
			if snapshot then
				count = count + 1
				local text = self:_describe(snapshot)
				lines[#lines + 1] = text
			end
		end
		if count == 0 then
			lines[#lines + 1] = "(none)"
		end
		local out = table.concat(lines, "\n")
		print(out)
		return out
	end

	-- 打印弹窗的 AX 树(定位按钮/文本结构用)
	function P:tree(maxDepth)
		local ax = require("dialogguard.ax")
		maxDepth = maxDepth or 6
		local lines = { "== dialog AX trees ==" }

		local function walk(node, depth)
			if not node or depth > maxDepth then
				return
			end
			local actions = {}
			local ok, names = pcall(function()
				return node:actionNames()
			end)
			if ok and type(names) == "table" then
				for _, name in ipairs(names) do
					actions[#actions + 1] = name
				end
			end
			lines[#lines + 1] = string.format("%s%s/%s title=%s desc=%s value=%s id=%s actions=%s",
				string.rep("  ", depth),
				tostring(attr(node, "AXRole")),
				tostring(attr(node, "AXSubrole")),
				quote(attr(node, "AXTitle")),
				quote(attr(node, "AXDescription")),
				quote(type(attr(node, "AXValue")) == "string" and attr(node, "AXValue") or nil),
				quote(attr(node, "AXIdentifier")),
				table.concat(actions, ","))

			local children = attr(node, "AXChildren")
			if type(children) == "table" then
				for _, child in ipairs(children) do
					walk(child, depth + 1)
				end
			end
		end

		for _, win in ipairs(ax.dialogWindows()) do
			local el = hs.axuielement.windowElement(win)
			local app = win:application()
			lines[#lines + 1] = string.format("-- pid=%s app=%s win=%s", tostring(app and app:pid()),
				tostring(app and app:name()), tostring(win:id()))
			walk(el, 0)
		end

		local out = table.concat(lines, "\n")
		print(out)
		return out
	end

	-- 运行状态:待处理弹窗、统计、最近日志
	function P:status()
		local lines = { "== dialogguard status ==" }

		local activeWatcher = P.watcher or opts.watcher
		if activeWatcher then
			local ws = activeWatcher:status()
			lines[#lines + 1] = string.format("watcher: running=%s sweep=%s observers=%s",
				tostring(ws.running), tostring(ws.sweepInterval), table.concat(ws.observers or {}, ","))
		end

		if opts.manager then
			local stats = opts.manager:stats()
			local parts = {}
			for key, value in pairs(stats or {}) do
				parts[#parts + 1] = string.format("%s=%s", key, tostring(value))
			end
			table.sort(parts)
			lines[#lines + 1] = "stats: " .. table.concat(parts, " ")

			for key, info in pairs(opts.manager:pending()) do
				lines[#lines + 1] = string.format("pending %s state=%s action=%s type=%s",
					tostring(key), tostring(info.state), tostring(info.action), tostring(info.kind))
			end
		end

		if opts.log and opts.log.recent then
			for _, line in ipairs(opts.log:recent(15)) do
				lines[#lines + 1] = line
			end
		end

		local out = table.concat(lines, "\n")
		print(out)
		return out
	end

	return P
end

return M
