-- policy.lua : 从弹窗按钮里挑出"最安全"的一个动作
--
-- 背景:
--   DialogGuard 只做一件事:在无人值守时替人拒绝系统弹窗。拒绝的方式不是
--   模拟键盘,而是用 AXPress 点一个明确的无害按钮。选错按钮的后果不对称——
--   "Don't Allow" / "Cancel" 只是拒绝一次请求,而 "Allow" / "Move to Trash" /
--   "Open Anyway" 会放行权限或破坏文件。所以本模块的所有模糊情况都返回
--   action="none",宁可不点。
--
-- 设计:
--   * 按 classify 给出的 kind 选按钮:
--       gatekeeper      -> 只接受"取消/关闭"类按钮:优先 cancel/取消,
--                          其次 done/完成(新版「无法验证」弹窗没有 Cancel,
--                          安全出口就是 Done);tcc 分支不接受 Done
--       tcc/tcc_file    -> 只接受拒绝类按钮(don't allow/…/不允许…);
--                          找不到拒绝按钮时才退而求其次选明确的"取消"
--   * 按钮标题先归一化再精确比较(大小写、弯引号、空白都不影响),
--     但返回给调用方的 buttonTitle 始终是 snapshot 里的**原始字符串**,
--     因为点击时要用它做精确定位。
--   * 只有 enabled == true 的按钮可选(契约要求,未知状态一律不点)。
--   * 同一归一化标题在按钮列表里出现多次 → 视为歧义,返回 none:
--     press 只知道标题,无法保证点到"那个"按钮,安全优先。
--
-- 安全红线(硬编码,任何配置都不能放开):
--   永不选择 ok / allow / open / open anyway / still open / move to trash /
--   delete / 好 / 允许 / 打开 / 仍要打开 / 移到废纸篓 / 删除。
--   该判断是归一化后的**精确相等**,所以 "don't allow" 不会被 "allow" 误伤。
--
-- 边界:
--   * 不 require classify(避免模块加载路径耦合),归一化逻辑在本文件内
--     独立实现;两处必须保持一致,改动时请同步。
--   * snapshot/buttons 结构异常时返回 none,不抛错。
--   * config 参数保留但不参与判定(签名与契约一致)。

local M = {}

--------------------------------------------------------------------
-- 文本归一化(与 classify.lua 保持一致)
--------------------------------------------------------------------

local QUOTE_REPLACEMENTS = {
	{ "\226\128\152", "'" }, -- ‘ U+2018
	{ "\226\128\153", "'" }, -- ’ U+2019
	{ "\226\128\154", "'" }, -- ‚ U+201A
	{ "\226\128\155", "'" }, -- ‛ U+201B
	{ "\226\128\156", '"' }, -- “ U+201C
	{ "\226\128\157", '"' }, -- ” U+201D
	{ "\226\128\158", '"' }, -- „ U+201E
	{ "\226\128\178", "'" }, -- ′ U+2032
	{ "\194\180", "'" },     -- ´ U+00B4
}

local function normalize(s)
	if type(s) ~= "string" then
		return ""
	end

	s = s:lower()
	for _, pair in ipairs(QUOTE_REPLACEMENTS) do
		s = s:gsub(pair[1], pair[2])
	end
	s = s:gsub("%s+", " ")
	s = s:gsub("^%s+", ""):gsub("%s+$", "")

	return s
end

M.normalize = normalize

--------------------------------------------------------------------
-- 按钮白名单 / 黑名单
--------------------------------------------------------------------

-- 拒绝类按钮(归一化后的精确标题)
local DENY_TITLES = {
	"don't allow",
	"do not allow",
	"deny",
	"不允许",
	"拒绝",
	"不予允许",
}

-- 取消类按钮(归一化后的精确标题),Gatekeeper 的第一优先出口
local CANCEL_TITLES = {
	"cancel",
	"取消",
}

-- Gatekeeper 的第二优先出口:新版「无法验证是否含恶意软件」弹窗只有 Done。
-- 注意 Done 只对 gatekeeper 生效,tcc 分支绝不能选它(点 Done 可能等于放行)。
local GATEKEEPER_DONE_TITLES = {
	"done",
	"完成",
}

-- 永不选择的按钮:放行类、破坏性类、以及"打开/删除"这类会改变系统状态的
local FORBIDDEN_TITLES = {
	"ok",
	"allow",
	"open",
	"open anyway",
	"still open",
	"move to trash",
	"delete",
	"好",
	"允许",
	"打开",
	"仍要打开",
	"移到废纸篓",
	"删除",
}

-- 把列表转成集合,查询是 O(1),也避免每次 decide 重建
local function toSet(list)
	local set = {}
	for _, item in ipairs(list) do
		set[normalize(item)] = true
	end
	return set
end

local DENY_SET = toSet(DENY_TITLES)
local CANCEL_SET = toSet(CANCEL_TITLES)
local GATEKEEPER_DONE_SET = toSet(GATEKEEPER_DONE_TITLES)
local FORBIDDEN_SET = toSet(FORBIDDEN_TITLES)

--------------------------------------------------------------------
-- 按钮挑选
--------------------------------------------------------------------

-- 在按钮列表里找唯一可选的候选按钮。
-- 返回: 原始标题, 状态
--   状态 "ok"        找到唯一安全按钮,标题为原始字符串
--   状态 "none"      没找到(或全部被禁用/被黑名单过滤)
--   状态 "ambiguous" 同标题按钮出现多次,无法确定点哪个
local function pickButton(buttons, candidates)
	if type(buttons) ~= "table" then
		return nil, "none"
	end

	-- 先统计归一化标题出现次数(包括 disabled 按钮):
	-- 只要同标题出现两次,即使其中一个是禁用的,也按歧义处理——
	-- press 只按标题定位,不能保证落到启用的那个上。
	local counts = {}
	for _, button in ipairs(buttons) do
		if type(button) == "table" and type(button.title) == "string" then
			local key = normalize(button.title)
			if key ~= "" then
				counts[key] = (counts[key] or 0) + 1
			end
		end
	end

	local foundTitle = nil
	local ambiguous = false

	for _, button in ipairs(buttons) do
		if type(button) == "table" and type(button.title) == "string" and button.enabled == true then
			local key = normalize(button.title)
			if key ~= "" and candidates[key] and not FORBIDDEN_SET[key] then
				if (counts[key] or 0) > 1 then
					ambiguous = true
					break
				end
				if foundTitle == nil then
					-- 保留原始标题(大小写/弯引号都不改),点击时要用它定位
					foundTitle = button.title
				end
			end
		end
	end

	if ambiguous then
		return nil, "ambiguous"
	end
	if foundTitle ~= nil then
		return foundTitle, "ok"
	end

	return nil, "none"
end

-- 统一构造返回值,保证结构固定
local function plan(action, buttonTitle, reason)
	return {
		action = action,
		buttonTitle = buttonTitle,
		reason = reason,
	}
end

--------------------------------------------------------------------
-- 对外接口
--------------------------------------------------------------------

-- decide(snapshot, classification, config)
--   -> { action = "deny"|"cancel"|"none", buttonTitle = <原始标题>|nil, reason = "" }
-- config 参数按契约保留,当前不参与判定
M.decide = function(snapshot, classification, config)
	local _ = config
	if type(snapshot) ~= "table" or type(classification) ~= "table" then
		return plan("none", nil, "invalid_input")
	end

	local kind = classification.kind
	local buttons = snapshot.buttons

	if kind == "gatekeeper" then
		-- 第一优先:Cancel / 取消(旧版「已损坏」弹窗)
		local title, status = pickButton(buttons, CANCEL_SET)
		if status == "ambiguous" then
			return plan("none", nil, "ambiguous_buttons")
		end
		if status == "ok" then
			return plan("cancel", title, "cancel_button")
		end

		-- 第二优先:Done / 完成(新版「无法验证」弹窗;动作语义等同取消)
		local doneTitle, doneStatus = pickButton(buttons, GATEKEEPER_DONE_SET)
		if doneStatus == "ambiguous" then
			return plan("none", nil, "ambiguous_buttons")
		end
		if doneStatus == "ok" then
			return plan("cancel", doneTitle, "done_button")
		end

		return plan("none", nil, "no_cancel_button")
	end

	if kind == "tcc_file_access" or kind == "tcc" then
		local title, status = pickButton(buttons, DENY_SET)
		if status == "ambiguous" then
			return plan("none", nil, "ambiguous_buttons")
		end
		if status == "ok" then
			return plan("deny", title, "deny_button")
		end

		-- 没有明确的拒绝按钮,但存在明确的"取消":拒绝的效果接近,可以接受
		local cancelTitle, cancelStatus = pickButton(buttons, CANCEL_SET)
		if cancelStatus == "ambiguous" then
			return plan("none", nil, "ambiguous_buttons")
		end
		if cancelStatus == "ok" then
			return plan("cancel", cancelTitle, "fallback_cancel")
		end

		return plan("none", nil, "no_safe_button")
	end

	-- app_dialog / not_dialog / 未知 kind:默认不处理
	return plan("none", nil, "kind_ignored")
end

return M
