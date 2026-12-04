-- init.local.example.lua —— 「本机私有配置」模板(本文件不会被加载)
--
-- 用法:
--   cp ~/.hammerspoon/init.local.example.lua ~/.hammerspoon/init.local.lua
--   按需取消注释,然后菜单栏 Hammerspoon → Reload Config
--
-- 约定:
--   - init.local.lua 已写进 .gitignore,只属于这台机器,不会提交、不会被 dotfiles 同步覆盖;
--   - 只需要写「和仓库默认值不一样」的项,其余沿用 local_config.lua 里的默认值;
--   - 映射表(appKeymap / dialogGuard / screenshot ...)逐键合并,数组(prefix / hhkbMods)整表替换;
--   - 想把某个默认项关掉,写 false 即可(如 appKeymap = { p = false })。
--
-- 迁移思路:
--   换机器 → clone dotfiles + 复制这份 init.local.lua(或只抄这几行差异),
--   机器 / 仓库之间的差异永远只存在于这一个小文件里。

return {
	-- 前缀键:hammerspoon 会整表替换,所以要写完整
	-- prefix = { "ctrl" },

	-- App 切换映射:只写差异,其余沿用默认;值为 false = 本机禁用该键
	-- appKeymap = {
	-- 	t = "com.googlecode.iterm2", -- 本机用 iTerm2 而不是 Warp
	-- 	p = false,                   -- 本机不装 ChatGPT App,去掉这个绑定
	-- },

	-- 需要从终端用 `hs -c '...'` / `hs -m` 遥控 Hammerspoon 时打开（默认关闭）
	-- ipc = { enabled = true },

	-- 无人值守主机(Mac mini / 远程机器)才打开弹窗超时拒绝
	-- dialogGuard = { enabled = true, timeout = 20 },

	-- 截图换个落盘目录
	-- screenshot = {
	-- 	DEST = os.getenv("HOME") .. "/Pictures/Screenshots",
	-- 	SOUND = true,
	-- },

	-- 关掉不用的模块
	-- autoime = { enabled = false },
	-- clock = { enabled = false },
	-- quitAll = { enabled = false },
	-- longshort = { enabled = true, key = "rightcmd", threshold = 0.4 },
	-- showLoadedAlert = false,

	-- 任意本机专属代码:在所有内置绑定之后执行;cfg 是合并后的完整配置
	-- onLoad = function(cfg)
	-- 	hs.hotkey.bind(cfg.prefix, "y", function()
	-- 		hs.alert.show("这台机器专属的快捷键")
	-- 	end)
	-- end,
}
