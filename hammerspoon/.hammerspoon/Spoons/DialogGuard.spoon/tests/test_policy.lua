-- test_policy.lua : policy.lua 单元测试
--
-- 覆盖点:
--   * gatekeeper 只选 cancel/取消;tcc* 优先 don't allow,其次 fallback cancel
--   * 安全红线:任何放行/破坏性按钮(Allow/Open/OK/Move to Trash/…)永不被选中
--   * 同标题按钮重复 → 歧义 → none;disabled 按钮不可选
--   * 返回的 buttonTitle 必须是 snapshot 里的原始字符串
--   * 输入异常时不抛错,返回 none

return function(t)
	local policy = require("dialogguard.policy")

	local function classification(kind)
		return { kind = kind, evidence = {} }
	end

	-- 用按钮标题数组快速构造 snapshot
	local function snapshotWith(buttonTitles, kind)
		local buttons = {}
		for index, title in ipairs(buttonTitles) do
			buttons[#buttons + 1] = {
				title = title,
				identifier = "action-button-" .. index,
				enabled = true,
				index = index,
			}
		end
		return t.snapshot({
			appName = kind == "gatekeeper" and "CoreServicesUIAgent" or "UserNotificationCenter",
			buttons = buttons,
			fingerprint = "fp-" .. kind .. "-" .. #buttons,
		})
	end

	local function decide(kind, buttonTitles, snapshotOverride)
		local snap = snapshotWith(buttonTitles, kind)
		for k, v in pairs(snapshotOverride or {}) do
			snap[k] = v
		end
		return policy.decide(snap, classification(kind), nil)
	end

	------------------------------------------------------------------
	-- TCC:拒绝类按钮
	------------------------------------------------------------------

	t.case("policy: TCC 选 U+2019 的 Don’t Allow,返回原始标题", function()
		local plan = decide("tcc_file_access", { "Don’t Allow", "Allow" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "Don’t Allow")
	end)

	t.case("policy: TCC 选 ASCII 的 Don't Allow", function()
		local plan = decide("tcc_file_access", { "Don't Allow", "Allow" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "Don't Allow")
	end)

	t.case("policy: TCC 中文「不允许」", function()
		local plan = decide("tcc", { "不允许", "允许" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "不允许")
	end)

	t.case("policy: TCC 中文「拒绝」", function()
		local plan = decide("tcc", { "拒绝", "好" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "拒绝")
	end)

	t.case("policy: TCC 大小写不敏感但返回原始大小写", function()
		local plan = decide("tcc", { "DENY", "ALLOW" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "DENY")
	end)

	t.case("policy: TCC 拒绝优先于取消", function()
		local plan = decide("tcc_file_access", { "Cancel", "Don’t Allow", "Allow" })
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "Don’t Allow")
	end)

	------------------------------------------------------------------
	-- TCC:安全红线
	------------------------------------------------------------------

	t.case("policy: TCC 只有 Allow 时返回 none(绝不点放行)", function()
		local plan = decide("tcc_file_access", { "Allow" })
		t.assertEqual(plan.action, "none")
		t.assertNil(plan.buttonTitle)
	end)

	t.case("policy: TCC 只有 Open / Open Anyway / OK 时返回 none", function()
		for _, title in ipairs({ "Open", "Open Anyway", "OK", "Still Open" }) do
			local plan = decide("tcc_file_access", { title })
			t.assertEqual(plan.action, "none", "按钮 " .. title)
			t.assertNil(plan.buttonTitle, "按钮 " .. title)
		end
	end)

	t.case("policy: TCC 只有破坏性按钮时返回 none", function()
		for _, title in ipairs({ "Move to Trash", "Delete", "删除", "移到废纸篓", "好", "允许", "打开", "仍要打开" }) do
			local plan = decide("tcc_file_access", { title })
			t.assertEqual(plan.action, "none", "按钮 " .. title)
		end
	end)

	t.case("policy: TCC 无安全按钮且无可取消时 fallback 到 Cancel", function()
		local plan = decide("tcc_file_access", { "Allow", "Cancel" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Cancel")
		t.assertEqual(plan.reason, "fallback_cancel")
	end)

	t.case("policy: TCC 中文 fallback 到「取消」", function()
		local plan = decide("tcc", { "允许", "取消" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "取消")
		t.assertEqual(plan.reason, "fallback_cancel")
	end)

	------------------------------------------------------------------
	-- Gatekeeper:只认取消
	------------------------------------------------------------------

	t.case("policy: Gatekeeper 选 Cancel,不选 Move to Trash", function()
		local plan = decide("gatekeeper", { "Move to Trash", "Cancel" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Cancel")
	end)

	t.case("policy: Gatekeeper 中文「取消」", function()
		local plan = decide("gatekeeper", { "移到废纸篓", "取消" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "取消")
	end)

	t.case("policy: Gatekeeper 只有 Move to Trash 时返回 none", function()
		local plan = decide("gatekeeper", { "Move to Trash" })
		t.assertEqual(plan.action, "none")
		t.assertNil(plan.buttonTitle)
	end)

	t.case("policy: Gatekeeper 不会把 Allow/Open 当取消", function()
		for _, title in ipairs({ "Allow", "Open", "OK", "Open Anyway" }) do
			local plan = decide("gatekeeper", { title })
			t.assertEqual(plan.action, "none", "按钮 " .. title)
		end
	end)

	t.case("policy: 新版 Gatekeeper(Not Opened)选 Done,不选 Move to Trash", function()
		local snap = t.snapshot({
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
		local plan = policy.decide(snap, classification("gatekeeper"), nil)
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Done")
		t.assertEqual(plan.reason, "done_button")
	end)

	t.case("policy: Gatekeeper 同时有 Cancel 和 Done 时优先 Cancel", function()
		local plan = decide("gatekeeper", { "Done", "Move to Trash", "Cancel" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Cancel")
		t.assertEqual(plan.reason, "cancel_button")
	end)

	t.case("policy: Gatekeeper 只有 Move to Trash + Done 时选 Done", function()
		local plan = decide("gatekeeper", { "Move to Trash", "Done" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Done")
	end)

	t.case("policy: Gatekeeper 中文「完成」也可作为安全出口", function()
		local plan = decide("gatekeeper", { "移到废纸篓", "完成" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "完成")
	end)

	t.case("policy: Gatekeeper 的 Done 被禁用时不点", function()
		local snap = snapshotWith({ "Move to Trash", "Done" }, "gatekeeper")
		snap.buttons[2].enabled = false
		local plan = policy.decide(snap, classification("gatekeeper"), nil)
		t.assertEqual(plan.action, "none")
	end)

	t.case("policy: Gatekeeper 两个 Done → 歧义 none", function()
		local plan = decide("gatekeeper", { "Done", "Done", "Move to Trash" })
		t.assertEqual(plan.action, "none")
		t.assertEqual(plan.reason, "ambiguous_buttons")
	end)

	t.case("policy: tcc 分支绝不选 Done(点 Done 可能等于放行)", function()
		local plan = decide("tcc_file_access", { "Allow", "Done" })
		t.assertEqual(plan.action, "none")
		t.assertNil(plan.buttonTitle)

		local plan2 = decide("tcc", { "Done" })
		t.assertEqual(plan2.action, "none")
	end)

	------------------------------------------------------------------
	-- 歧义 / enabled
	------------------------------------------------------------------

	t.case("policy: 同标题 Don’t Allow 出现两次 → 歧义 none", function()
		local plan = decide("tcc_file_access", { "Don’t Allow", "Don’t Allow", "Allow" })
		t.assertEqual(plan.action, "none")
		t.assertEqual(plan.reason, "ambiguous_buttons")
	end)

	t.case("policy: 弯引号/ASCII 混写的相同标题也算歧义", function()
		local plan = decide("tcc_file_access", { "Don’t Allow", "Don't Allow", "Allow" })
		t.assertEqual(plan.action, "none")
		t.assertEqual(plan.reason, "ambiguous_buttons")
	end)

	t.case("policy: Gatekeeper 两个 Cancel → 歧义 none", function()
		local plan = decide("gatekeeper", { "Cancel", "Cancel", "Move to Trash" })
		t.assertEqual(plan.action, "none")
		t.assertEqual(plan.reason, "ambiguous_buttons")
	end)

	t.case("policy: disabled 的 Don’t Allow 不可选", function()
		local snap = snapshotWith({ "Don’t Allow", "Allow" }, "tcc_file_access")
		snap.buttons[1].enabled = false
		local plan = policy.decide(snap, classification("tcc_file_access"), nil)
		t.assertEqual(plan.action, "none")
	end)

	t.case("policy: enabled 缺省(非 true)不可选", function()
		local snap = snapshotWith({ "Don’t Allow", "Allow" }, "tcc_file_access")
		snap.buttons[1].enabled = nil
		local plan = policy.decide(snap, classification("tcc_file_access"), nil)
		t.assertEqual(plan.action, "none")
	end)

	------------------------------------------------------------------
	-- 非目标类型 / 异常输入
	------------------------------------------------------------------

	t.case("policy: app_dialog / not_dialog 一律 none", function()
		t.assertEqual(decide("app_dialog", { "Don’t Allow", "Cancel" }).action, "none")
		t.assertEqual(decide("not_dialog", { "Cancel" }).action, "none")
	end)

	t.case("policy: 未知 kind 一律 none", function()
		local plan = policy.decide(
			snapshotWith({ "Don’t Allow" }, "tcc"),
			classification("something_else"),
			nil
		)
		t.assertEqual(plan.action, "none")
	end)

	t.case("policy: classification 缺失 / snapshot 异常不抛错", function()
		t.assertEqual(policy.decide(t.snapshot(), nil, nil).action, "none")
		t.assertEqual(policy.decide(nil, classification("tcc"), nil).action, "none")
	end)

	t.case("policy: snapshot 没有 buttons / buttons 非表 → none", function()
		local snap = t.snapshot()
		snap.buttons = nil
		t.assertEqual(policy.decide(snap, classification("tcc_file_access"), nil).action, "none")

		snap.buttons = "oops"
		t.assertEqual(policy.decide(snap, classification("tcc_file_access"), nil).action, "none")

		snap.buttons = {}
		t.assertEqual(policy.decide(snap, classification("tcc_file_access"), nil).action, "none")
	end)

	t.case("policy: 非字符串标题 / 非 table 按钮被忽略", function()
		local snap = t.snapshot({
			buttons = {
				12,
				{ title = nil, enabled = true },
				{ title = "Don’t Allow", enabled = true, index = 1 },
			},
		})
		local plan = policy.decide(snap, classification("tcc_file_access"), nil)
		t.assertEqual(plan.action, "deny")
		t.assertEqual(plan.buttonTitle, "Don’t Allow")
	end)

	t.case("policy: 返回结构固定为 action/buttonTitle/reason", function()
		local plan = decide("tcc_file_access", { "Don’t Allow", "Allow" })
		t.assertType(plan, "table")
		t.assertType(plan.action, "string")
		t.assertType(plan.buttonTitle, "string")
		t.assertType(plan.reason, "string")
	end)
	------------------------------------------------------------------
	-- Gatekeeper: 下载确认弹窗(Cancel / Open,绝不能点 Open)
	------------------------------------------------------------------

	t.case("policy: Gatekeeper 下载确认选 Cancel,不选 Open", function()
		local plan = decide("gatekeeper", { "Cancel", "Open" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Cancel")
	end)

	t.case("policy: Gatekeeper 下载确认只有 Open 时返回 none", function()
		local plan = decide("gatekeeper", { "Open" })
		t.assertEqual(plan.action, "none")
		t.assertEqual(plan.buttonTitle, nil)
	end)

	t.case("policy: Gatekeeper 下载确认按钮顺序变化仍选 Cancel", function()
		local plan = decide("gatekeeper", { "Open", "Cancel" })
		t.assertEqual(plan.action, "cancel")
		t.assertEqual(plan.buttonTitle, "Cancel")
	end)


end
