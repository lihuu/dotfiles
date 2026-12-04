-- config.lua : DialogGuard 配置默认值与合并规则
--
-- 背景:
--   DialogGuard 的配置来自两个地方——模块里的默认值,和用户在 init.lua 里
--   写的覆盖项。这里只做纯数据处理,不读文件、不碰 hs.*,方便被 manager /
--   probe / 单元测试在任何 Lua 5.4 环境里直接加载。
--
-- 设计:
--   * M.defaults 是唯一权威默认值表,其它模块的默认行为必须与它一致。
--   * M.merge(base, override) 做浅拷贝:先拷 base,再用 override 里"非 nil"
--     的字段覆盖。明确不用 deep merge:配置里没有嵌套表,浅拷贝语义最可预测。
--   * override 里出现 defaults 没有的键时原样保留(向前兼容新配置项),但
--     逻辑模块只读自己认识的键。
--   * M.load(override) 是 merge(M.defaults, override) 的糖,供 init.lua 使用。
--
-- 边界:
--   * 不校验类型/取值范围(timeout 负数、verifyAttempts 非整数等由 manager
--     做防御性归一化),这里保持"只合并、不判断"。
--   * 返回值是新表;base 与 override 都不会被修改。嵌套值仍是同一引用。

local M = {}

-- 默认配置:
--   enabled        总开关;false 时 manager:scan 直接返回 false
--   timeout        检测到目标弹窗后等多少秒才动手(无人值守场景的核心参数)
--   debug          是否输出 debug 级日志(由调用方的 logger 决定怎么用)
--   dryRun         只记录"将要点击哪个按钮",不真的 press
--   verifyDelay    点击后等多久再抓一次快照验证结果(秒)
--   verifyAttempts 验证阶段最多抓取几次(>=1 由 manager 归一化)
--   sweepInterval  watcher 低频补扫间隔(秒);<=0 关闭补扫。补扫用于兜底
--                  漏掉的窗口事件,并在窗口消失时通知 manager:close(key)。
M.defaults = {
	enabled = true,
	timeout = 15,
	debug = false,
	dryRun = false,
	verifyDelay = 1.0,
	verifyAttempts = 2,
	sweepInterval = 5.0,
}

-- 合并配置:浅拷贝 + nil 不覆盖默认值
-- base 省略时用 M.defaults 充当基准
function M.merge(base, override)
	base = base or M.defaults

	local out = {}
	for k, v in pairs(base) do
		out[k] = v
	end

	if type(override) == "table" then
		-- pairs 本身会跳过 nil 值,这里的 v ~= nil 是对未来改成 ipairs 等
		-- 写法时的显式保险,语义就是"用户没写的字段别动"
		for k, v in pairs(override) do
			if v ~= nil then
				out[k] = v
			end
		end
	end

	return out
end

-- 便捷入口:默认值 + 用户覆盖
function M.load(override)
	return M.merge(M.defaults, override)
end

return M
