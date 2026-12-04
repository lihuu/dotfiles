-- classify.lua : 把 AX 快照归类成 DialogGuard 关心的窗口类型
--
-- 背景:
--   无人值守任务最常被两类系统弹窗卡住:
--     1) TCC 权限弹窗(UserNotificationCenter / tccd / SecurityAgent),
--        典型文案 "…would like to access files in your Documents folder.",
--        按钮是 "Don't Allow"(真实字符串用 U+2019 弯引号)/ "Allow";
--     2) Gatekeeper「已损坏/无法验证」弹窗(CoreServicesUIAgent),
--        按钮是 "Move to Trash" / "Cancel"。
--   本模块只负责"这是不是我们该处理的弹窗、属于哪一类",不做点击决策。
--
-- 设计:
--   * 判定顺序:not_dialog(看 subrole)→ gatekeeper(owner + 特征短语)→
--     tcc(owner 或权限短语;文本里再出现目录关键字则升级为 tcc_file_access)
--     → app_dialog(是弹窗但不认识)。
--   * 文本统一归一化:小写、各种弯引号→ ASCII 引号、空白压缩。
--     这样 "Don’t Allow" / "Don't Allow" 都能落到 "don't allow"。
--   * owner 判定同时看 appName 与 bundleID,bundleID 可能为 nil。
--   * evidence 记录命中的 owner 与短语,便于在控制台排查"为什么这样判"。
--
-- 边界:
--   * 只读 snapshot 字段(texts/title/desc 拼在一起做文本匹配),不依赖
--     按钮文本,也不调用任何 hs.* API。
--   * snapshot 缺失/类型不对时返回 not_dialog,永不抛错。
--   * config 参数保留但不参与判定(签名与契约一致,方便后续加白/黑名单)。
--   * 子串匹配是有意为之:中文短语、目录关键字都以 find(..., true) 处理。

local M = {}

--------------------------------------------------------------------
-- 文本归一化
--------------------------------------------------------------------

-- 弯引号/全角引号的字节序列 → ASCII 引号。
-- 这些字节都 >= 0x80,在 Lua 模式里都是普通字符,可以直接 gsub。
local QUOTE_REPLACEMENTS = {
	{ "\226\128\152", "'" }, -- ‘ U+2018
	{ "\226\128\153", "'" }, -- ’ U+2019(真实按钮 "Don’t Allow" 用的这个)
	{ "\226\128\154", "'" }, -- ‚ U+201A
	{ "\226\128\155", "'" }, -- ‛ U+201B
	{ "\226\128\156", '"' }, -- “ U+201C
	{ "\226\128\157", '"' }, -- ” U+201D
	{ "\226\128\158", '"' }, -- „ U+201E
	{ "\226\128\178", "'" }, -- ′ U+2032
	{ "\194\180", "'" },     -- ´ U+00B4
}

-- 归一化:小写 + 弯引号转 ASCII + 压缩空白 + 去首尾空白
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
-- 分类规则表
--------------------------------------------------------------------

-- 只有这些 subrole 才可能是我们要处理的"弹窗"
local DIALOG_SUBROLES = {
	AXDialog = true,
	AXSystemDialog = true,
	AXSheet = true,
}

-- Gatekeeper 弹窗的宿主进程
local GATEKEEPER_OWNER_NAMES = {
	"coreservicesuiagent",
}
local GATEKEEPER_BUNDLE_IDS = {
	"com.apple.coreservices.uiagent",
}

-- TCC 权限弹窗的宿主进程
local TCC_OWNER_NAMES = {
	"usernotificationcenter",
	"tccd",
	"securityagent",
}
local TCC_BUNDLE_IDS = {
	"com.apple.usernotificationcenter",
	"com.apple.tccd",
	"com.apple.securityagent",
}

-- Gatekeeper 特征短语(归一化后匹配;长短语放前面,evidence 更精确)。
-- 分两代文案:
--   旧版「已损坏/未验证开发者」:is damaged and can't be opened / developer cannot be verified;
--   新版「无法验证是否含恶意软件」(macOS 15+ 的无签名/未公证程序):
--     "“GKX86” Not Opened" + "Apple could not verify … is free of malware …",
--     按钮是 Move to Trash / Done(没有 Cancel,安全出口是 Done)。
-- 这些短语只在 owner 是 CoreServicesUIAgent 时才会命中,泛化风险可控。
local GATEKEEPER_PHRASES = {
	"cannot be opened because the developer cannot be verified",
	"is damaged and can't be opened",
	"apple cannot check it for malicious software",
	"are you sure you want to open it",
	"are you sure you want to run it",
	"could not verify",
	"cannot be verified",
	"is free of malware",
	"not opened",
	"unidentified developer",
	"确定要打开它吗",
	"确定要运行它吗",
	"无法打开",
	"身份不明的开发者",
	"已损坏",
	"无法验证",
	"无法检查",
	"未打开",
}

-- TCC 权限申请特征短语(长短语放前面,避免被自己的前缀抢先命中)。
-- 除文件/文件夹访问外,还覆盖 macOS 常见权限弹窗:
--   屏幕录制  would like to record this computer's screen and audio
--   本地网络  would like to find and connect to devices on your local network
--   蓝牙      would like to use Bluetooth
-- 这些短语只决定"是不是 TCC 弹窗",动作仍由 policy 限定为拒绝/取消。
local TCC_PHRASES = {
	"would like to access data from other apps",
	"would like to find and connect",
	"would like to record",
	"would like to use bluetooth",
	"would like to access",
	"wants to access",
	"would like to control",
	"想要查找并连接",
	"想要使用蓝牙",
	"想要录制",
	"想要访问",
	"想访问",
	"想要控制",
	"想要使用",
}

-- 出现这些词说明是"文件/目录访问"权限,可以给出更精确的 kind
local FILE_ACCESS_PHRASES = {
	"files in your",
	"folder",
	"桌面",
	"文稿",
	"下载",
}

--------------------------------------------------------------------
-- 内部工具
--------------------------------------------------------------------

-- 在名字/bundle id 里找已知 owner。返回命中的原始值与来源(appName/bundleID)
local function matchOwner(snapshot, names, bundleIDs)
	local appName = normalize(snapshot.appName)
	local bundleID = normalize(snapshot.bundleID)

	for _, name in ipairs(names) do
		if appName ~= "" and appName:find(name, 1, true) then
			return snapshot.appName, "appName"
		end
	end
	for _, bundle in ipairs(bundleIDs) do
		if bundleID ~= "" and bundleID:find(bundle, 1, true) then
			return snapshot.bundleID, "bundleID"
		end
	end

	return nil, nil
end

-- 把 texts / title / desc 拼成一段归一化文本,作为短语匹配的语料
local function buildText(snapshot)
	local parts = {}

	if type(snapshot.texts) == "table" then
		for _, item in ipairs(snapshot.texts) do
			if type(item) == "string" then
				parts[#parts + 1] = item
			end
		end
	end
	if type(snapshot.title) == "string" then
		parts[#parts + 1] = snapshot.title
	end
	if type(snapshot.desc) == "string" then
		parts[#parts + 1] = snapshot.desc
	end

	return normalize(table.concat(parts, " "))
end

-- evidence 同时维护两种视图:
--   * 命名字段(owner / tccPhrase / …):逻辑与测试按名字读,稳定;
--   * 数组摘要("owner=…"):probe 里 table.concat(evidence, ",") 直接可读。
local function note(evidence, text)
	evidence[#evidence + 1] = text
end

-- 在归一化文本里找第一个命中的短语
local function findPhrase(text, phrases)
	for _, phrase in ipairs(phrases) do
		if text:find(phrase, 1, true) then
			return phrase
		end
	end
	return nil
end

--------------------------------------------------------------------
-- 对外接口
--------------------------------------------------------------------

-- classify(snapshot, config) -> { kind = ..., evidence = {...} }
-- kind: "tcc_file_access" | "tcc" | "gatekeeper" | "app_dialog" | "not_dialog"
-- config 参数按契约保留,当前不参与判定
M.classify = function(snapshot, config)
	local _ = config
	if type(snapshot) ~= "table" then
		local evidence = { reason = "snapshot_missing" }
		note(evidence, "reason=snapshot_missing")
		return { kind = "not_dialog", evidence = evidence }
	end

	-- 1) 不是弹窗窗口(含 subrole nil / AXStandardWindow 等)
	if not DIALOG_SUBROLES[snapshot.subrole] then
		local evidence = {
			reason = "subrole_not_dialog",
			subrole = snapshot.subrole,
		}
		note(evidence, "subrole=" .. tostring(snapshot.subrole))
		return { kind = "not_dialog", evidence = evidence }
	end

	local text = buildText(snapshot)
	local evidence = { normalizedText = text }

	-- 2) Gatekeeper:必须 owner 命中 + 特征短语命中,二者缺一不可
	local gkOwner, gkOwnerSource = matchOwner(
		snapshot,
		GATEKEEPER_OWNER_NAMES,
		GATEKEEPER_BUNDLE_IDS
	)
	local gkPhrase = findPhrase(text, GATEKEEPER_PHRASES)
	if gkOwner ~= nil and gkPhrase ~= nil then
		evidence.owner = gkOwner
		evidence.ownerSource = gkOwnerSource
		evidence.gatekeeperPhrase = gkPhrase
		note(evidence, "owner=" .. tostring(gkOwner))
		note(evidence, "ownerSource=" .. tostring(gkOwnerSource))
		note(evidence, "gatekeeperPhrase=" .. gkPhrase)
		return { kind = "gatekeeper", evidence = evidence }
	end

	-- 3) TCC:owner 命中,或文本命中权限短语;目录关键字再升级为文件访问
	local tccOwner, tccOwnerSource = matchOwner(snapshot, TCC_OWNER_NAMES, TCC_BUNDLE_IDS)
	local tccPhrase = findPhrase(text, TCC_PHRASES)
	if tccOwner ~= nil or tccPhrase ~= nil then
		evidence.owner = tccOwner
		evidence.ownerSource = tccOwnerSource
		evidence.tccPhrase = tccPhrase

		if tccOwner ~= nil then
			note(evidence, "owner=" .. tostring(tccOwner))
			note(evidence, "ownerSource=" .. tostring(tccOwnerSource))
		end
		if tccPhrase ~= nil then
			note(evidence, "tccPhrase=" .. tccPhrase)
		end

		local filePhrase = findPhrase(text, FILE_ACCESS_PHRASES)
		if filePhrase ~= nil then
			evidence.fileAccessPhrase = filePhrase
			note(evidence, "fileAccessPhrase=" .. filePhrase)
			return { kind = "tcc_file_access", evidence = evidence }
		end

		return { kind = "tcc", evidence = evidence }
	end

	-- 4) 是弹窗,但不是我们的目标(默认不处理)
	evidence.reason = "no_target_phrase"
	note(evidence, "reason=no_target_phrase")
	return { kind = "app_dialog", evidence = evidence }
end

return M
