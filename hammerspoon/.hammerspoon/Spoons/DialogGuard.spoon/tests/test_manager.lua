-- test_manager.lua : manager.lua 状态机测试(假时钟 + 桩依赖)
--
-- 覆盖点:
--   * config.merge 的浅拷贝 / nil 不覆盖语义
--   * 非目标窗口 / app_dialog 忽略,且 skip 日志同 key 只记一次
--   * TCC 检测 → 到点重新抓取 → 点击 Don’t Allow → 验证成功
--   * Gatekeeper 检测 → 到点点击 Cancel
--   * 到点前窗口关闭 → closed_before_timeout,不点击
--   * 到点 fingerprint 变化 → aborted_changed,不点击
--   * 到点重新决策结果变化 → aborted_policy_changed,不点击
--   * 重复 scan 不重置计时;fingerprint 变化会重启计时(changed_restart)
--   * 已处理(done)的 key 在 close 前被忽略;close 后可重新检测
--   * 多弹窗独立计时;stop() 取消所有计时器和验证
--   * dryRun 不点击;press 失败记 press_failed 并按验证流程给 result_unknown
--   * 验证重试:第一次仍在、第二次消失 → result_success
--   * 依赖桩抛错 → internal_error,不影响后续状态
--
-- 测试手法:
--   用假时钟接管 deps.after/now,时间只在 clock.advance 时前进;
--   capture/press 默认读写 rt.snapshots,可以按用例覆盖成脚本化的桩。

return function(t)
	local config = require("dialogguard.config")
	local classify = require("dialogguard.classify")
	local policy = require("dialogguard.policy")
	local manager = require("dialogguard.manager")

	------------------------------------------------------------------
	-- 假时钟
	------------------------------------------------------------------

	local function makeClock()
		local clock = {
			t = 1000,
			timers = {},
			seq = 0,
		}

		function clock.now()
			return clock.t
		end

		function clock.after(seconds, fn)
			clock.seq = clock.seq + 1
			local handle = {
				id = clock.seq,
				at = clock.t + seconds,
				fn = fn,
				stopped = false,
			}
			function handle:stop()
				self.stopped = true
			end
			clock.timers[#clock.timers + 1] = handle
			return handle
		end

		-- 推进时间:按时间顺序触发到期计时器(含推进过程中新排的)
		function clock.advance(seconds)
			local target = clock.t + seconds

			while true do
				local bestIndex = nil
				local best = nil
				for index, handle in ipairs(clock.timers) do
					if not handle.stopped and handle.at <= target then
						if best == nil
							or handle.at < best.at
							or (handle.at == best.at and handle.id < best.id)
						then
							best = handle
							bestIndex = index
						end
					end
				end

				if best == nil then
					break
				end

				table.remove(clock.timers, bestIndex)
				clock.t = best.at
				best.fn()
			end

			clock.t = target
		end

		function clock.pending()
			local count = 0
			for _, handle in ipairs(clock.timers) do
				if not handle.stopped then
					count = count + 1
				end
			end
			return count
		end

		return clock
	end

	------------------------------------------------------------------
	-- 运行时桩
	------------------------------------------------------------------

	local function makeRuntime(opts)
		opts = opts or {}

		-- 单测固定用 15s 超时(与产品默认值解耦:默认值是给真机用的,
		-- 测试只关心"到点前后"的状态机行为)
		local testConfig = { timeout = 15 }
		for key, value in pairs(opts.config or {}) do
			testConfig[key] = value
		end

		local clock = makeClock()
		local rt = {
			clock = clock,
			logs = {},
			presses = {},
			snapshots = {},
			config = config.load(testConfig),
			captureCount = 0,
		}

		function rt.log(level, event, detail)
			t.assertType(detail, "table", "日志 detail 必须是 table(" .. tostring(event) .. ")")
			rt.logs[#rt.logs + 1] = {
				level = level,
				event = event,
				detail = detail,
			}
		end

		function rt.capture(key)
			rt.captureCount = rt.captureCount + 1
			if opts.capture then
				return opts.capture(key, rt)
			end
			return rt.snapshots[key]
		end

		function rt.press(snapshot, buttonTitle)
			rt.presses[#rt.presses + 1] = {
				key = snapshot.key,
				title = buttonTitle,
			}
			if opts.press then
				return opts.press(snapshot, buttonTitle, rt)
			end
			-- 默认模拟"点击后弹窗消失"
			rt.snapshots[snapshot.key] = nil
			return true, nil
		end

		local afterFn = opts.after or clock.after

		local classifyFn = opts.classify or function(snapshot)
			return classify.classify(snapshot, rt.config)
		end
		local decideFn = opts.decide or function(snapshot, classification)
			return policy.decide(snapshot, classification, rt.config)
		end

		rt.mgr = manager.new({
			config = rt.config,
			classify = classifyFn,
			decide = decideFn,
			now = clock.now,
			after = afterFn,
			capture = rt.capture,
			press = rt.press,
			log = rt.log,
		})

		function rt.setSnapshot(snapshot)
			rt.snapshots[snapshot.key] = snapshot
		end

		function rt.events(name)
			local list = {}
			for _, item in ipairs(rt.logs) do
				if item.event == name then
					list[#list + 1] = item
				end
			end
			return list
		end

		function rt.countEvent(name)
			return #rt.events(name)
		end

		function rt.lastEvent(name)
			local list = rt.events(name)
			return list[#list]
		end

		return rt
	end

	-- map 的键数量(pending() 返回按 key 索引的 map)
	local function countKeys(tbl)
		local n = 0
		for _ in pairs(tbl) do
			n = n + 1
		end
		return n
	end

	-- 把两条日志事件名按顺序取出来,方便断言流程
	local function eventNames(rt)
		local names = {}
		for _, item in ipairs(rt.logs) do
			names[#names + 1] = item.event
		end
		return names
	end

	------------------------------------------------------------------
	-- config.lua
	------------------------------------------------------------------

	t.case("config: merge 用默认值补齐缺失字段", function()
		local merged = config.merge(config.defaults, { timeout = 30 })
		t.assertEqual(merged.timeout, 30)
		t.assertEqual(merged.enabled, true)
		t.assertEqual(merged.verifyAttempts, 2)
		-- sweepInterval 是运行期可调的配置项(默认值可能随补扫成本调整),
		-- 这里只断言"merge 后保留默认值",不硬编码具体秒数
		t.assertEqual(merged.sweepInterval, config.defaults.sweepInterval)
	end)

	t.case("config: merge 不改 base/override 原表", function()
		local base = { timeout = 15 }
		local override = { timeout = 20 }
		local merged = config.merge(base, override)
		t.assertEqual(base.timeout, 15)
		t.assertEqual(override.timeout, 20)
		merged.timeout = 99
		t.assertEqual(base.timeout, 15)
	end)

	t.case("config: merge 时 nil 字段不覆盖默认值", function()
		local merged = config.merge(config.defaults, { timeout = nil, debug = false })
		t.assertEqual(merged.timeout, config.defaults.timeout)
		t.assertEqual(merged.debug, false)
	end)

	t.case("config: merge 保留未知字段(向前兼容)", function()
		local merged = config.merge(config.defaults, { futureOption = "x" })
		t.assertEqual(merged.futureOption, "x")
	end)

	t.case("config: load 等价于 merge(defaults, override)", function()
		local merged = config.load({ dryRun = true })
		t.assertEqual(merged.dryRun, true)
		t.assertEqual(merged.timeout, config.defaults.timeout)
		t.assertNotEqual(merged, config.defaults, "load 应返回新表")
	end)

	------------------------------------------------------------------
	-- 忽略分支
	------------------------------------------------------------------

	t.case("manager: enabled=false 直接返回 false,不建计时器", function()
		local rt = makeRuntime({ config = { enabled = false } })
		local snap = t.snapshot()
		t.assertFalse(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(#rt.logs, 0)
		t.assertEqual(countKeys(rt.mgr:pending()), 0)
	end)

	t.case("manager: 非弹窗窗口忽略,skip 同 key 只记一次", function()
		local rt = makeRuntime()
		local snap = t.snapshot({ subrole = "AXStandardWindow" })

		t.assertFalse(rt.mgr:scan(snap))
		t.assertFalse(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(rt.countEvent("skip"), 1)

		local entry = rt.lastEvent("skip")
		t.assertEqual(entry.level, "debug")
		t.assertEqual(entry.detail.kind, "not_dialog")
	end)

	t.case("manager: app_dialog 忽略,不建计时器", function()
		local rt = makeRuntime()
		local snap = t.snapshot({
			appName = "Terminal",
			bundleID = "com.apple.Terminal",
			texts = { "要安装命令行开发者工具吗?" },
		})

		t.assertFalse(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(rt.countEvent("skip"), 1)
		t.assertEqual(rt.lastEvent("skip").detail.kind, "app_dialog")
	end)

	t.case("manager: 分类/决策桩抛错 → internal_error,不建计时器", function()
		local rt = makeRuntime({
			classify = function()
				error("boom")
			end,
		})

		t.assertFalse(rt.mgr:scan(t.snapshot()))
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(rt.countEvent("internal_error"), 1)
		t.assertEqual(rt.lastEvent("internal_error").level, "error")
		t.assertEqual(rt.lastEvent("internal_error").detail.step, "classify")
	end)

	------------------------------------------------------------------
	-- 正常流程
	------------------------------------------------------------------

	t.case("manager: TCC 检测 → 到点点击 Don’t Allow → 验证成功", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 1)
		t.assertEqual(countKeys(rt.mgr:pending()), 1)

		local detected = rt.lastEvent("detected")
		t.assertEqual(detected.level, "info")
		t.assertEqual(detected.detail.app, "UserNotificationCenter")
		t.assertEqual(detected.detail.pid, 1010)
		t.assertEqual(detected.detail.kind, "tcc_file_access")
		t.assertEqual(detected.detail.action, "deny")
		t.assertEqual(detected.detail.buttonTitle, "Don’t Allow")
		t.assertEqual(detected.detail.timeout, 15)
		t.assertEqual(detected.detail.time, 1000)

		-- 未到点不动手
		rt.clock.advance(14)
		t.assertEqual(#rt.presses, 0)

		-- 到点:点击 → 验证
		rt.clock.advance(1)
		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.presses[1].title, "Don’t Allow")
		t.assertEqual(rt.presses[1].key, snap.key)
		t.assertEqual(rt.countEvent("action"), 1)
		t.assertEqual(rt.lastEvent("action").level, "info")

		-- 验证延时后抓取:默认 press 已清掉弹窗 → 成功
		rt.clock.advance(1)
		t.assertEqual(rt.countEvent("result_success"), 1)
		t.assertEqual(rt.lastEvent("result_success").level, "info")
		t.assertEqual(rt.lastEvent("result_success").detail.buttonTitle, "Don’t Allow")

		t.assertEqual(rt.mgr:stats().action, 1)
		t.assertEqual(rt.mgr:stats().resultSuccess, 1)
		t.assertEqual(rt.mgr:stats().pending, 0)
		t.assertEqual(countKeys(rt.mgr:pending()), 0)
	end)

	t.case("manager: Gatekeeper 到点点击 Cancel(不点 Move to Trash)", function()
		local rt = makeRuntime()
		local snap = t.snapshot({
			appName = "CoreServicesUIAgent",
			bundleID = "com.apple.coreservices.uiagent",
			texts = { "“DocProbe” is damaged and can’t be opened." },
			buttons = {
				{ title = "Move to Trash", identifier = "a1", enabled = true, index = 1 },
				{ title = "Cancel", identifier = "a2", enabled = true, index = 2 },
			},
			fingerprint = "fp-gatekeeper",
		})
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		t.assertEqual(rt.lastEvent("detected").detail.kind, "gatekeeper")
		t.assertEqual(rt.lastEvent("detected").detail.action, "cancel")

		rt.clock.advance(15)
		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.presses[1].title, "Cancel")

		rt.clock.advance(1)
		t.assertEqual(rt.countEvent("result_success"), 1)
	end)

	------------------------------------------------------------------
	-- 到点复核失败的三种情况
	------------------------------------------------------------------

	t.case("manager: 到点前窗口关闭 → closed_before_timeout,不点击", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.snapshots[snap.key] = nil -- 模拟人在到点前处理掉了

		rt.clock.advance(15)
		t.assertEqual(#rt.presses, 0)
		t.assertEqual(rt.countEvent("closed_before_timeout"), 1)
		t.assertEqual(rt.lastEvent("closed_before_timeout").level, "info")
		t.assertEqual(rt.mgr:stats().closedBeforeTimeout, 1)

		-- done[key] 生效:窗口即使重新出现也忽略,直到 close
		t.assertFalse(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 0)
	end)

	t.case("manager: 到点 fingerprint 变化 → aborted_changed,不点击", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		-- 同一窗口换了内容(指纹变)
		local changed = t.snapshot({ fingerprint = "fp-changed", texts = { "别的内容" } })
		rt.snapshots[snap.key] = changed

		rt.clock.advance(15)
		t.assertEqual(#rt.presses, 0)
		t.assertEqual(rt.countEvent("aborted_changed"), 1)
		t.assertEqual(rt.lastEvent("aborted_changed").level, "warn")
		t.assertEqual(rt.lastEvent("aborted_changed").detail.oldFingerprint, "fp-tcc-docprobe")
		t.assertEqual(rt.lastEvent("aborted_changed").detail.newFingerprint, "fp-changed")
		t.assertEqual(rt.mgr:stats().abortedChanged, 1)
	end)

	t.case("manager: 到点重新决策结果变化 → aborted_policy_changed,不点击", function()
		local calls = 0
		local rt = makeRuntime({
			decide = function()
				calls = calls + 1
				if calls == 1 then
					return { action = "deny", buttonTitle = "Don’t Allow", reason = "deny_button" }
				end
				return { action = "none", buttonTitle = nil, reason = "no_safe_button" }
			end,
		})
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		rt.clock.advance(15)
		t.assertEqual(#rt.presses, 0)
		t.assertEqual(rt.countEvent("aborted_policy_changed"), 1)
		t.assertEqual(rt.lastEvent("aborted_policy_changed").level, "warn")
		t.assertEqual(rt.mgr:stats().abortedPolicyChanged, 1)
	end)

	------------------------------------------------------------------
	-- 重复 scan / 指纹变化
	------------------------------------------------------------------

	t.case("manager: 重复 scan 相同 fingerprint 不重置计时", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.clock.advance(10)
		t.assertTrue(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 1, "不应新增计时器")
		t.assertEqual(rt.countEvent("detected"), 1)

		rt.clock.advance(5) -- 累计 15 秒,应在 1015 触发
		t.assertEqual(rt.clock.t, 1015)
		t.assertEqual(#rt.presses, 1)
	end)

	t.case("manager: fingerprint 变化 → changed_restart,按新快照重新计时", function()
		local rt = makeRuntime()
		local first = t.snapshot()
		rt.setSnapshot(first)
		t.assertTrue(rt.mgr:scan(first))

		rt.clock.advance(5) -- t=1005
		local second = t.snapshot({ fingerprint = "fp-second" })
		rt.setSnapshot(second)
		t.assertTrue(rt.mgr:scan(second))

		t.assertEqual(rt.countEvent("changed_restart"), 1)
		t.assertEqual(rt.lastEvent("changed_restart").level, "warn")
		t.assertEqual(rt.lastEvent("changed_restart").detail.oldFingerprint, "fp-tcc-docprobe")
		t.assertEqual(rt.lastEvent("changed_restart").detail.newFingerprint, "fp-second")
		t.assertEqual(rt.clock.pending(), 1, "旧计时器应被停掉")

		-- 原计时点 1015 不触发,新计时点 1020 才触发
		rt.clock.advance(10) -- t=1015
		t.assertEqual(#rt.presses, 0)
		rt.clock.advance(5) -- t=1020
		t.assertEqual(#rt.presses, 1)
	end)

	t.case("manager: 已处理(done)后在 close 前忽略,close 后可重新检测", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.clock.advance(16) -- 点击 + 验证成功,t=1016
		t.assertEqual(rt.countEvent("result_success"), 1)

		t.assertFalse(rt.mgr:scan(snap), "done 之后应忽略")
		t.assertEqual(rt.clock.pending(), 0)

		rt.mgr:close(snap.key)
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap), "close 后应能重新检测")
		t.assertEqual(rt.clock.pending(), 1)
	end)

	------------------------------------------------------------------
	-- 多弹窗 / stop
	------------------------------------------------------------------

	t.case("manager: 多弹窗独立计时,close 一个不影响另一个", function()
		local rt = makeRuntime()
		local a = t.snapshot({ key = "111:1", pid = 111, fingerprint = "fp-a" })
		local b = t.snapshot({ key = "222:2", pid = 222, fingerprint = "fp-b" })
		rt.setSnapshot(a)
		rt.setSnapshot(b)

		t.assertTrue(rt.mgr:scan(a))
		t.assertTrue(rt.mgr:scan(b))
		t.assertEqual(rt.clock.pending(), 2)
		t.assertEqual(countKeys(rt.mgr:pending()), 2)

		rt.clock.advance(10)
		rt.mgr:close(a.key) -- 人在中途关掉了 a

		rt.clock.advance(5) -- b 到点
		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.presses[1].key, b.key)
	end)

	t.case("manager: stop() 取消检测计时器并清空状态", function()
		local rt = makeRuntime()
		local a = t.snapshot({ key = "111:1", fingerprint = "fp-a" })
		local b = t.snapshot({ key = "222:2", fingerprint = "fp-b" })
		rt.setSnapshot(a)
		rt.setSnapshot(b)
		t.assertTrue(rt.mgr:scan(a))
		t.assertTrue(rt.mgr:scan(b))

		rt.mgr:stop()
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(countKeys(rt.mgr:pending()), 0)

		rt.clock.advance(100)
		t.assertEqual(#rt.presses, 0)
	end)

	t.case("manager: stop() 也取消验证计时器", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		rt.clock.advance(15) -- 点击,进入验证等待
		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.clock.pending(), 1, "验证计时器应在排队")

		rt.mgr:stop()
		t.assertEqual(rt.clock.pending(), 0)

		local capturesAfterStop = rt.captureCount
		rt.clock.advance(10)
		t.assertEqual(rt.captureCount, capturesAfterStop)
		t.assertEqual(rt.countEvent("result_success"), 0)
		t.assertEqual(rt.countEvent("result_unknown"), 0)
	end)

	------------------------------------------------------------------
	-- dryRun / 失败路径 / 验证重试
	------------------------------------------------------------------

	t.case("manager: dryRun 不点击,仍走验证流程", function()
		local rt = makeRuntime({ config = { dryRun = true } })
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.clock.advance(15)

		t.assertEqual(#rt.presses, 0)
		t.assertEqual(rt.countEvent("dry_run"), 1)
		t.assertEqual(rt.lastEvent("dry_run").level, "info")
		t.assertEqual(rt.lastEvent("dry_run").detail.buttonTitle, "Don’t Allow")
		t.assertEqual(rt.mgr:stats().dryRun, 1)

		-- dryRun 下弹窗不会消失:两次验证后记 result_unknown
		rt.clock.advance(1)
		rt.clock.advance(1)
		t.assertEqual(rt.countEvent("result_unknown"), 1)
		t.assertEqual(rt.lastEvent("result_unknown").level, "warn")
		t.assertEqual(rt.lastEvent("result_unknown").detail.attempts, 2)
	end)

	t.case("manager: press 失败 → press_failed(error),验证后 result_unknown", function()
		local rt = makeRuntime({
			press = function()
				return false, "kAXErrorFailure"
			end,
		})
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.clock.advance(15)

		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.countEvent("press_failed"), 1)
		t.assertEqual(rt.lastEvent("press_failed").level, "error")
		t.assertEqual(rt.lastEvent("press_failed").detail.err, "kAXErrorFailure")
		t.assertEqual(rt.mgr:stats().pressFailed, 1)

		-- 弹窗还在:验证两次后 result_unknown
		rt.clock.advance(2)
		t.assertEqual(rt.countEvent("result_unknown"), 1)
		t.assertEqual(rt.lastEvent("result_unknown").detail.attempts, 2)
	end)

	t.case("manager: 验证第一次仍在、第二次消失 → result_success(attempts=2)", function()
		local rt
		local index = 0
		rt = makeRuntime({
			capture = function(key)
				index = index + 1
				-- 1: 到点抓取;2: 验证第 1 次;3: 验证第 2 次
				if index >= 3 then
					return nil
				end
				return rt.snapshots[key]
			end,
			-- 点击成功但弹窗还在(模拟点击生效有延迟),由 capture 桩决定何时消失
			press = function()
				return true, nil
			end,
		})
		local snap = t.snapshot()
		rt.setSnapshot(snap)

		t.assertTrue(rt.mgr:scan(snap))
		rt.clock.advance(15) -- 到点点击
		rt.clock.advance(1)  -- 验证第 1 次:仍在 → 再排一次
		t.assertEqual(rt.countEvent("result_unknown"), 0)
		rt.clock.advance(1)  -- 验证第 2 次:消失 → 成功
		t.assertEqual(rt.countEvent("result_success"), 1)
		t.assertEqual(rt.lastEvent("result_success").detail.attempts, 2)
		t.assertEqual(rt.mgr:stats().resultSuccess, 1)
	end)

	------------------------------------------------------------------
	-- close() 的三种阶段语义
	------------------------------------------------------------------

	t.case("manager: 点击后验证未完成时 close → result_success(reason=window_closed)", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		rt.clock.advance(15) -- 点击成功,验证计时器排队(t=1016)
		t.assertEqual(rt.countEvent("action"), 1)
		t.assertEqual(rt.clock.pending(), 1)
		t.assertEqual(rt.mgr:stats().resultSuccess, 0)

		-- watcher 的 windowDestroyed / 补扫关闭检测走这里
		rt.mgr:close(snap.key)

		t.assertEqual(rt.countEvent("result_success"), 1)
		local entry = rt.lastEvent("result_success")
		t.assertEqual(entry.level, "info")
		t.assertEqual(entry.detail.reason, "window_closed")
		t.assertEqual(entry.detail.action, "deny")
		t.assertEqual(entry.detail.buttonTitle, "Don’t Allow")
		t.assertType(entry.detail.attempts, "number")
		t.assertTrue(entry.detail.attempts >= 1, "attempts 至少记 1")
		t.assertEqual(rt.mgr:stats().resultSuccess, 1)
		t.assertEqual(rt.mgr:stats().closed, 0, "成功确认不应再计 closed")

		-- 验证计时器已取消:不再抓取,也不会再出 result_unknown
		local captures = rt.captureCount
		rt.clock.advance(10)
		t.assertEqual(rt.captureCount, captures)
		t.assertEqual(rt.countEvent("result_unknown"), 0)
		t.assertEqual(rt.countEvent("result_success"), 1)
	end)

	t.case("manager: 计时阶段 close → closed+1,不产生 result_*", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		rt.mgr:close(snap.key)

		t.assertEqual(rt.mgr:stats().closed, 1)
		t.assertEqual(rt.countEvent("result_success"), 0)
		t.assertEqual(rt.countEvent("result_unknown"), 0)
		t.assertEqual(rt.countEvent("closed_pending"), 1)
		t.assertEqual(rt.lastEvent("closed_pending").level, "info")
		t.assertEqual(rt.clock.pending(), 0)
		t.assertEqual(countKeys(rt.mgr:pending()), 0)

		rt.clock.advance(30)
		t.assertEqual(#rt.presses, 0)
	end)

	t.case("manager: 无活跃状态时 close 不重复计 closed", function()
		local rt = makeRuntime()
		rt.mgr:close("999:9")
		rt.mgr:close("999:9")
		t.assertEqual(rt.mgr:stats().closed, 0)
		t.assertEqual(#rt.logs, 0)
	end)

	------------------------------------------------------------------
	-- 状态查询
	------------------------------------------------------------------

	t.case("manager: pending() 是 key 索引的 map,支持 watcher 关闭检测", function()
		local rt = makeRuntime()
		local a = t.snapshot({ key = "111:1", fingerprint = "fp-a" })
		local b = t.snapshot({ key = "222:2", fingerprint = "fp-b" })
		rt.setSnapshot(a)
		rt.setSnapshot(b)
		t.assertTrue(rt.mgr:scan(a))
		t.assertTrue(rt.mgr:scan(b))

		-- 模拟 watcher.sweep:遍历 pending 的 key,抓不到就 close
		rt.snapshots[a.key] = nil
		for key in pairs(rt.mgr:pending()) do
			if rt.snapshots[key] == nil then
				rt.mgr:close(key)
			end
		end

		t.assertEqual(countKeys(rt.mgr:pending()), 1)
		rt.clock.advance(15)
		t.assertEqual(#rt.presses, 1)
		t.assertEqual(rt.presses[1].key, b.key)
	end)

	t.case("manager: stop() 能停掉把 stop 挂在 metatable 上的句柄(模拟 hs.timer)", function()
		local stopped = 0
		local rt
		rt = makeRuntime({
			after = function(seconds, fn)
				local inner = rt.clock.after(seconds, fn)
				-- hs.timer 句柄是 userdata,方法经 __index 取得;这里用等价形状模拟
				return setmetatable({}, {
					__index = {
						stop = function()
							inner:stop()
							stopped = stopped + 1
						end,
					},
				})
			end,
		})
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))
		t.assertEqual(rt.clock.pending(), 1)

		rt.mgr:stop()
		t.assertTrue(stopped >= 1, "stop() 应调用句柄的 stop 方法")
		t.assertEqual(rt.clock.pending(), 0)
	end)

	t.case("manager: pending()/stats() 字段符合契约", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		t.assertTrue(rt.mgr:scan(snap))

		local pending = rt.mgr:pending()
		t.assertEqual(countKeys(pending), 1)
		local item = pending[snap.key]
		t.assertNotNil(item, "pending() 应按 key 索引")
		t.assertEqual(item.state, "counting")
		t.assertEqual(item.key, snap.key)
		t.assertEqual(item.app, "UserNotificationCenter")
		t.assertEqual(item.pid, 1010)
		t.assertEqual(item.kind, "tcc_file_access")
		t.assertEqual(item.action, "deny")
		t.assertEqual(item.buttonTitle, "Don’t Allow")
		t.assertEqual(item.fingerprint, "fp-tcc-docprobe")
		t.assertEqual(item.remaining, 15)

		local stats = rt.mgr:stats()
		t.assertEqual(stats.pending, 1)
		t.assertEqual(stats.detected, 1)
		t.assertEqual(stats.action, 0)
		t.assertTrue(stats.enabled)
	end)

	t.case("manager: 所有日志 detail 都是 table", function()
		local rt = makeRuntime()
		local snap = t.snapshot()
		rt.setSnapshot(snap)
		rt.mgr:scan(snap)
		rt.clock.advance(17)

		t.assertTrue(#rt.logs > 0)
		for _, item in ipairs(rt.logs) do
			t.assertType(item.level, "string")
			t.assertType(item.event, "string")
			t.assertType(item.detail, "table", "事件 " .. item.event)
		end
	end)

	t.case("manager: new 缺少依赖时报错", function()
		t.assertError(function()
			manager.new({})
		end)
		t.assertError(function()
			manager.new({ classify = function() end })
		end)
	end)
end
