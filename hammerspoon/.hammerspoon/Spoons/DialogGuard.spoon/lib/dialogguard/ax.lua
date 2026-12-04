-- dialogguard/ax.lua : Accessibility 适配层
--
-- 职责(只做「读快照」和「按标题点按钮」两件事):
--   * 把 hs.window / hs.axuielement 读到的弹窗信息压成一个纯 Lua 表(snapshot),
--     交给 classify/policy/manager 判断,便于单测与复用;
--   * 在超时后按「精确标题」重新定位按钮并执行 AXPress;
--   * 全程只读窗口内容,不修改任何系统设置、不绕过 TCC。
--
-- 本机实测结论(macOS 27.2):
--   * TCC 文件访问弹窗:UserNotificationCenter 进程,窗口 subrole=AXSystemDialog;
--     文本在 AXStaticText 的 AXValue;按钮 "Don’t Allow"(U+2019 弯引号)/"Allow",
--     AXIdentifier 分别是 action-button-2 / action-button-1;AXPress 后弹窗关闭,
--     请求进程收到 EPERM 继续执行。
--   * Gatekeeper「已损坏」弹窗:CoreServicesUIAgent 进程,subrole=AXSystemDialog;
--     按钮 "Move to Trash" / "Cancel";AXPress Cancel 后弹窗关闭。
--   * performAction 成功时返回值常常是一个随即失效的元素(*element invalid*),
--     不能拿返回值当成功依据 —— 是否真正关闭一律由 manager 事后重新抓取验证。
--
-- 安全边界:
--   * 只读取 AXStaticText 的 AXValue;AXTextField/AXTextArea 的值(可能含密码)
--     一律跳过,不落日志。
--   * 只按调用方给定的「精确标题」点按钮;不按坐标、不做模糊匹配。

local M = {}

-- 视为「对话框/弹窗」的窗口 subrole
local DIALOG_SUBROLES = {
	AXDialog = true,
	AXSystemDialog = true,
	AXSheet = true,
}

-- 读取 AX 属性(元素可能随时失效,统一 pcall + 返回 nil)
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

-- 字符串化:AXValue 有时是 AXTextMarker 等 userdata,统一丢弃
local function asText(value)
	if type(value) == "string" then
		return value
	end
	return nil
end

function M.isDialogSubrole(subrole)
	return subrole ~= nil and DIALOG_SUBROLES[subrole] == true
end

-- 普通窗口不值得抓快照。注意:Gatekeeper 弹窗虽然来自后台 agent,
-- 但 hs.window.allWindows() 里依然在,subrole=AXSystemDialog。
function M.isDialogWindow(win)
	if not win then
		return false
	end
	local ok, subrole = pcall(function()
		return win:subrole()
	end)
	return ok and M.isDialogSubrole(subrole)
end

-- djb2 变体:把快照的可变内容压成短摘要,用于「到点时窗口有没有变」的比较
local function fingerprint(snapshot)
	local parts = {
		tostring(snapshot.subrole),
		tostring(snapshot.title),
	}
	for _, text in ipairs(snapshot.texts) do
		parts[#parts + 1] = text
	end
	for _, button in ipairs(snapshot.buttons) do
		parts[#parts + 1] = tostring(button.title) .. "|" .. tostring(button.identifier) .. "|" .. tostring(button.enabled)
	end

	local payload = table.concat(parts, "\1")
	local hash = 5381
	for i = 1, #payload do
		hash = (hash * 33 + payload:byte(i)) % 4294967296
	end
	return string.format("%08x:%d", hash, #payload)
end

-- 遍历窗口下 AX 子树,收集按钮与静态文本
local MAX_DEPTH = 6
local MAX_NODES = 300

local function collect(el, buttons, texts)
	local visited = 0

	local function walk(node, depth)
		if not node or depth > MAX_DEPTH or visited >= MAX_NODES then
			return
		end
		visited = visited + 1

		local role = attr(node, "AXRole")
		if role == "AXButton" then
			local title = asText(attr(node, "AXTitle"))
			if title and title ~= "" then
				buttons[#buttons + 1] = {
					title = title,
					identifier = asText(attr(node, "AXIdentifier")),
					enabled = attr(node, "AXEnabled") ~= false,
					index = #buttons + 1,
				}
			end
		elseif role == "AXStaticText" then
			local value = asText(attr(node, "AXValue"))
			if value and value ~= "" then
				texts[#texts + 1] = value
			end
		end

		local children = attr(node, "AXChildren")
		if type(children) == "table" then
			for _, child in ipairs(children) do
				walk(child, depth + 1)
				if visited >= MAX_NODES then
					return
				end
			end
		end
	end

	walk(el, 0)
end

local function makeKey(pid, win)
	local id = win:id()
	if id ~= nil then
		return string.format("%d:%d", pid, id)
	end
	-- 极少见:拿不到 CGWindowID 时退化为 pid+AX 标识
	return string.format("%d:ax:%s", pid, tostring(attr(hs.axuielement.windowElement(win), "AXIdentifier")))
end

-- 把一个窗口压成 snapshot;非弹窗返回 nil
function M.snapshot(win)
	if not win then
		return nil
	end

	local ok, el = pcall(function()
		return hs.axuielement.windowElement(win)
	end)
	if not ok or not el then
		return nil
	end

	local subrole = attr(el, "AXSubrole") or win:subrole()
	if not M.isDialogSubrole(subrole) then
		return nil
	end

	local app = win:application()
	local pid = app and app:pid() or el:pid()

	local buttons, texts = {}, {}
	collect(el, buttons, texts)

	local snapshot = {
		key = makeKey(pid, win),
		pid = pid,
		appName = app and app:name() or nil,
		bundleID = app and app:bundleID() or nil,
		role = attr(el, "AXRole") or win:role(),
		subrole = subrole,
		title = asText(attr(el, "AXTitle")) or win:title() or "",
		desc = asText(attr(el, "AXDescription")) or "",
		texts = texts,
		buttons = buttons,
		capturedAt = os.time(),
	}
	snapshot.fingerprint = fingerprint(snapshot)

	return snapshot
end

-- 按 key 找回当前窗口(窗口可能已关、id 可能被复用,所以要校验 pid)
function M.findWindow(key)
	if type(key) ~= "string" then
		return nil
	end
	local wantPid, wantId = key:match("^(%d+):(%d+)$")
	if not wantId then
		return nil
	end
	wantPid = tonumber(wantPid)
	wantId = tonumber(wantId)

	local function matches(win)
		if not win or win:id() ~= wantId then
			return false
		end
		local app = win:application()
		return app ~= nil and app:pid() == wantPid
	end

	local direct = hs.window.get(wantId)
	if matches(direct) then
		return direct
	end

	-- hs.window.get 对部分系统弹窗可能拿不到,退化为全量扫描
	for _, win in ipairs(hs.window.allWindows()) do
		if matches(win) then
			return win
		end
	end
	return nil
end

-- 重新抓取指定 key 的 snapshot;窗口不在(或已不是弹窗)返回 nil
function M.capture(key)
	local win = M.findWindow(key)
	if not win then
		return nil
	end
	return M.snapshot(win)
end

-- 当前所有弹窗(用于启动时补扫 / 诊断)
function M.dialogWindows()
	local out = {}
	for _, win in ipairs(hs.window.allWindows()) do
		if M.isDialogWindow(win) then
			out[#out + 1] = win
		end
	end
	return out
end

-- 指定进程的所有窗口(后台 agent 的弹窗只出现在这里,不一定进 hs.window.filter)
function M.appWindows(pid)
	local app = hs.application.get(pid)
	if not app then
		return {}
	end
	return app:allWindows() or {}
end

-- 在窗口内按精确标题找按钮(返回元素列表,由调用方处理 0/1/多 的情形)
function M.findButtons(win, title)
	local el = hs.axuielement.windowElement(win)
	if not el then
		return {}
	end

	local found = {}
	local function walk(node, depth)
		if not node or depth > MAX_DEPTH or #found > 4 then
			return
		end
		if attr(node, "AXRole") == "AXButton" and asText(attr(node, "AXTitle")) == title then
			found[#found + 1] = node
		end
		local children = attr(node, "AXChildren")
		if type(children) == "table" then
			for _, child in ipairs(children) do
				walk(child, depth + 1)
			end
		end
	end

	walk(el, 0)
	return found
end

-- 按精确标题点击按钮。
-- 返回 ok, err:
--   ok=true         已向系统提交 AXPress(是否真的关闭由 manager 验证)
--   ok=false, err   窗口没了/按钮没了/标题重复/按钮禁用/AX 拒绝
function M.press(snapshot, buttonTitle)
	if not snapshot or type(buttonTitle) ~= "string" or buttonTitle == "" then
		return false, "invalid_argument"
	end

	local win = M.findWindow(snapshot.key)
	if not win then
		return false, "window_gone"
	end

	-- 二次校验:仍然是弹窗,且 pid 对得上(防止窗口 id 复用导致点错)
	if not M.isDialogWindow(win) then
		return false, "not_dialog"
	end
	local app = win:application()
	if not app or app:pid() ~= snapshot.pid then
		return false, "pid_mismatch"
	end

	local buttons = M.findButtons(win, buttonTitle)
	if #buttons == 0 then
		return false, "button_not_found"
	end
	if #buttons > 1 then
		return false, "button_ambiguous"
	end

	local target = buttons[1]
	if attr(target, "AXEnabled") == false then
		return false, "button_disabled"
	end

	local result, err = target:performAction("AXPress")
	if result == false then
		return false, err or "press_rejected"
	end
	if result == nil then
		return false, err or "ax_error"
	end

	return true
end

return M
