-- test_classify.lua : classify.lua 单元测试
--
-- 覆盖点:
--   * subrole 归一化(只看 AXDialog/AXSystemDialog/AXSheet,其余 or nil → not_dialog)
--   * Gatekeeper:必须 owner(CoreServicesUIAgent / bundleID) + 特征短语同时命中
--   * TCC:owner 或权限短语命中即可;带目录关键字时升级为 tcc_file_access
--   * 文本归一化:U+2019 弯引号 / ASCII 撇号 / 大小写 / 多空白
--   * 不认识但确实是弹窗 → app_dialog;快照异常 → not_dialog 且不抛错

return function(t)
	local config = require("dialogguard.config")
	local classify = require("dialogguard.classify")

	local function classifySnapshot(over)
		return classify.classify(t.snapshot(over), config.load())
	end

	------------------------------------------------------------------
	-- 非弹窗窗口
	------------------------------------------------------------------

	t.case("classify: subrole=nil 判为 not_dialog", function()
		local snap = t.snapshot()
		snap.subrole = nil
		local result = classify.classify(snap, config.load())
		t.assertEqual(result.kind, "not_dialog")
		t.assertEqual(result.evidence.reason, "subrole_not_dialog")
	end)

	t.case("classify: AXStandardWindow 判为 not_dialog", function()
		local result = classifySnapshot({ subrole = "AXStandardWindow" })
		t.assertEqual(result.kind, "not_dialog")
	end)

	t.case("classify: 未知 subrole 判为 not_dialog", function()
		local result = classifySnapshot({ subrole = "AXPopover" })
		t.assertEqual(result.kind, "not_dialog")
	end)

	t.case("classify: AXDialog 是合法弹窗(默认 TCC 文案 → tcc_file_access)", function()
		local result = classifySnapshot({ subrole = "AXDialog" })
		t.assertEqual(result.kind, "tcc_file_access")
	end)

	t.case("classify: AXSheet 是合法弹窗(Gatekeeper 文案 → gatekeeper)", function()
		local result = classifySnapshot({
			subrole = "AXSheet",
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = { "“Foo” is damaged and can’t be opened. You should move it to the Trash." },
		})
		t.assertEqual(result.kind, "gatekeeper")
	end)

	------------------------------------------------------------------
	-- Gatekeeper
	------------------------------------------------------------------

	t.case("classify: Gatekeeper 英文「已损坏」", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = { "“DocProbe” is damaged and can't be opened." },
		})
		t.assertEqual(result.kind, "gatekeeper")
		t.assertEqual(result.evidence.owner, "CoreServicesUIAgent")
		t.assertEqual(result.evidence.ownerSource, "appName")
		t.assertMatch(result.evidence.gatekeeperPhrase, "damaged")
	end)

	t.case("classify: Gatekeeper 仅凭 bundleID 也识别", function()
		local result = classifySnapshot({
			appName = "SomeHelper",
			bundleID = "com.apple.CoreServices.UIAgent",
			texts = { "“Foo” cannot be opened because the developer cannot be verified." },
		})
		t.assertEqual(result.kind, "gatekeeper")
		t.assertEqual(result.evidence.ownerSource, "bundleID")
	end)

	t.case("classify: Gatekeeper 中文「身份不明的开发者」", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = { "无法打开“DocProbe”,因为无法验证开发者身份,身份不明的开发者。" },
		})
		t.assertEqual(result.kind, "gatekeeper")
	end)

	t.case("classify: Gatekeeper 中文「已损坏」", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			texts = { "“DocProbe”已损坏,无法打开。" },
		})
		t.assertEqual(result.kind, "gatekeeper")
	end)

	t.case("classify: Gatekeeper 新版「Not Opened / could not verify」变体", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			title = "",
			texts = {
				"“GKX86” Not Opened",
				"Apple could not verify “GKX86” is free of malware that may harm your Mac or compromise your privacy.",
			},
			buttons = {
				{ title = "Move to Trash", identifier = "action-button--992", enabled = true, index = 1 },
				{ title = "Done", identifier = "action-button--997", enabled = true, index = 2 },
			},
			fingerprint = "fp-gatekeeper-x86",
		})
		t.assertEqual(result.kind, "gatekeeper")
		t.assertEqual(result.evidence.owner, "CoreServicesUIAgent")
		t.assertMatch(result.evidence.gatekeeperPhrase, "could not verify")
	end)

	t.case("classify: Gatekeeper 中文新版「未打开 / 无法检查」", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = {
				"“GKX86”未打开",
				"Apple 无法检查“GKX86”是否包含可能损害 Mac 或危及隐私的恶意软件。",
			},
			buttons = {
				{ title = "移到废纸篓", enabled = true, index = 1 },
				{ title = "完成", enabled = true, index = 2 },
			},
			fingerprint = "fp-gatekeeper-x86-zh",
		})
		t.assertEqual(result.kind, "gatekeeper")
	end)

	t.case("classify: 有 Gatekeeper 文案但 owner 不符 → 不算 gatekeeper", function()
		local result = classifySnapshot({
			appName = "Finder",
			bundleID = "com.apple.finder",
			texts = { "“Foo” is damaged and can't be opened." },
		})
		t.assertNotEqual(result.kind, "gatekeeper")
		t.assertEqual(result.kind, "app_dialog")
	end)

	------------------------------------------------------------------
	-- TCC
	------------------------------------------------------------------

	t.case("classify: TCC 文件访问(英文,owner=UserNotificationCenter)", function()
		local result = classifySnapshot()
		t.assertEqual(result.kind, "tcc_file_access")
		t.assertEqual(result.evidence.owner, "UserNotificationCenter")
		t.assertMatch(result.evidence.fileAccessPhrase, "files in your")
	end)

	t.case("classify: TCC 文件访问(中文「文稿」)", function()
		local result = classifySnapshot({
			texts = { "“终端”想要访问“文稿”文件夹中的文件。" },
		})
		t.assertEqual(result.kind, "tcc_file_access")
		t.assertNotNil(result.evidence.fileAccessPhrase)
	end)

	t.case("classify: TCC 非文件类(相机) → tcc", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” wants to access your camera." },
		})
		t.assertEqual(result.kind, "tcc")
	end)

	t.case("classify: TCC 靠文案识别(owner 不是 TCC 进程)", function()
		local result = classifySnapshot({
			appName = "Finder",
			bundleID = "com.apple.finder",
			texts = { "“DocProbe” would like to access your mic." },
		})
		t.assertEqual(result.kind, "tcc")
		t.assertMatch(result.evidence.tccPhrase, "would like to access")
	end)

	t.case("classify: TCC 中文「想要控制」", function()
		local result = classifySnapshot({
			texts = { "“DocProbe”想要控制“系统事件”。" },
		})
		t.assertEqual(result.kind, "tcc")
	end)

	t.case("classify: TCC 「想要使用」不带目录词 → tcc", function()
		local result = classifySnapshot({
			texts = { "“DocProbe”想要使用“提醒事项”。" },
		})
		t.assertEqual(result.kind, "tcc")
	end)

	t.case("classify: TCC 屏幕录制 → tcc(不是文件类)", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” would like to record this computer's screen and audio." },
		})
		t.assertEqual(result.kind, "tcc")
		t.assertMatch(result.evidence.tccPhrase, "would like to record")
	end)

	t.case("classify: TCC 本地网络 → tcc", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” would like to find and connect to devices on your local network." },
		})
		t.assertEqual(result.kind, "tcc")
		t.assertMatch(result.evidence.tccPhrase, "would like to find and connect")
	end)

	t.case("classify: TCC 蓝牙 → tcc", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” would like to use Bluetooth." },
		})
		t.assertEqual(result.kind, "tcc")
		t.assertMatch(result.evidence.tccPhrase, "would like to use bluetooth")
	end)

	t.case("classify: TCC 中文录制/查找连接/蓝牙 → tcc", function()
		local result = classifySnapshot({
			texts = {
				"“DocProbe”想要录制此电脑的屏幕和音频。",
				"“DocProbe”想要查找并连接本地网络上的设备。",
				"“DocProbe”想要使用蓝牙。",
			},
		})
		t.assertEqual(result.kind, "tcc")
	end)

	t.case("classify: 含 files in your 的权限弹窗仍为 tcc_file_access", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” would like to access files in your Documents folder." },
		})
		t.assertEqual(result.kind, "tcc_file_access")
	end)

	t.case("classify: tccd / SecurityAgent owner 也识别为 TCC", function()
		t.assertEqual(classifySnapshot({ appName = "tccd", texts = {} }).kind, "tcc")
		t.assertEqual(classifySnapshot({
			appName = "SecurityAgent",
			texts = { "“DocProbe” wants to access your Documents folder." },
		}).kind, "tcc_file_access")
	end)

	------------------------------------------------------------------
	-- app_dialog / 异常输入
	------------------------------------------------------------------

	t.case("classify: 普通弹窗无目标短语 → app_dialog", function()
		local result = classifySnapshot({
			appName = "Terminal",
			bundleID = "com.apple.Terminal",
			texts = { "要安装命令行开发者工具吗?" },
			buttons = {
				{ title = "安装", enabled = true, index = 1 },
				{ title = "取消", enabled = true, index = 2 },
			},
		})
		t.assertEqual(result.kind, "app_dialog")
		t.assertEqual(result.evidence.reason, "no_target_phrase")
	end)

	t.case("classify: snapshot 为 nil / 非 table 不抛错", function()
		t.assertEqual(classify.classify(nil, config.load()).kind, "not_dialog")
		t.assertEqual(classify.classify("x", config.load()).kind, "not_dialog")
	end)

	t.case("classify: texts 缺失/为空也能安全归类", function()
		local snap = t.snapshot({
			appName = "Finder",
			bundleID = "com.apple.finder",
			texts = {},
		})
		local result = classify.classify(snap, config.load())
		t.assertEqual(result.kind, "app_dialog")
	end)

	------------------------------------------------------------------
	-- 归一化
	------------------------------------------------------------------

	t.case("classify: evidence 数组摘要可供 probe 直接 concat", function()
		local result = classifySnapshot()
		t.assertType(result.evidence[1], "string")
		local summary = table.concat(result.evidence, ",")
		t.assertMatch(summary, "owner=")
		t.assertMatch(summary, "tccPhrase=")
	end)

	t.case("normalize: U+2019 弯引号转 ASCII 撇号", function()
		t.assertEqual(classify.normalize("Don’t Allow"), "don't allow")
		t.assertEqual(classify.normalize("Don’t"), "don't")
	end)

	t.case("normalize: 各种弯引号/双引号统一", function()
		t.assertEqual(classify.normalize("“DocProbe”"), "\"docprobe\"")
		t.assertEqual(classify.normalize("‘a’"), "'a'")
	end)

	t.case("normalize: 压缩空白并去首尾", function()
		t.assertEqual(classify.normalize("  Don’t \t\n  Allow  "), "don't allow")
	end)

	t.case("normalize: 非字符串输入返回空串", function()
		t.assertEqual(classify.normalize(nil), "")
		t.assertEqual(classify.normalize(123), "")
	end)

	t.case("normalize: 大小写不敏感(evidence 里是归一化文本)", function()
		local result = classifySnapshot({
			texts = { "“DocProbe” WOULD LIKE TO ACCESS FILES IN YOUR Documents Folder." },
		})
		t.assertEqual(result.kind, "tcc_file_access")
		t.assertMatch(result.evidence.normalizedText, "would like to access")
	end)
	------------------------------------------------------------------
	-- Gatekeeper: 从互联网下载的“确定要打开吗”同意弹窗
	------------------------------------------------------------------

	t.case("classify: Gatekeeper 英文「下载确认」(are you sure you want to open it)", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = {
				"“ThirdProbe2” is an app downloaded from the Internet. Are you sure you want to open it?",
				"Safari downloaded this file today at 11:03 PM. Apple checked it for malicious software and none was detected.",
			},
		})
		t.assertEqual(result.kind, "gatekeeper")
		t.assertEqual(result.evidence.gatekeeperPhrase, "are you sure you want to open it")
	end)

	t.case("classify: Gatekeeper 中文「下载确认」(确定要打开它吗)", function()
		local result = classifySnapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = { "“Probe”是从互联网下载的App。确定要打开它吗？" },
		})
		t.assertEqual(result.kind, "gatekeeper")
		t.assertEqual(result.evidence.gatekeeperPhrase, "确定要打开它吗")
	end)

	t.case("classify: 下载确认文案但 owner 不是 CoreServicesUIAgent → 不误判", function()
		local result = classifySnapshot({
			appName = "SomeThirdPartyApp",
			bundleID = "com.example.thirdparty",
			texts = { "Are you sure you want to open it?" },
		})
		t.assertEqual(result.kind, "app_dialog")
	end)


end
