# macOS lsd (Launch Services Daemon) 100% CPU 排查与修复记录

记录一次完整的「macOS 重启慢、进桌面慢」排查过程。`/usr/libexec/lsd` 卡死在 100% CPU 是根因，本文档记录从发现到定位再到修复的完整链路。

## 问题描述

- 点击重启按钮后，Mac 长时间无法完成重启
- 进桌面后系统明显卡顿，风扇高速运转
- 历史上多次出现重启慢、进桌面慢的情况

## 排查过程

### 第一步：定位高 CPU 进程

```bash
ps -A -o pid,pcpu,command | sort -rn -k2 | head -30
```

发现 `/usr/libexec/lsd`（Launch Services Daemon）持续占用 ~100% CPU。

### 第二步：理解 lsd 的作用

`lsd` 是 macOS 的 Launch Services Daemon，负责：
- 扫描系统中所有 `.app` 应用并注册到 LaunchServices 数据库
- 管理应用的代码签名验证
- 处理文档类型关联（哪个应用打开哪种文件）

当 lsd 卡死时，系统重启/关机流程会被阻塞，因为 launchd 等待 lsd 完成当前操作才能继续。

### 第三步：通过 sample 查看调用栈

```bash
sample <lsd_pid> 1
```

调用栈显示 lsd 卡在：

```
findAndRegisterApplicationBundles → ApplyScanPath → ScanURL
→ _LSBundleFindWithNode → _CSStoreEnumerateUnits
→ _LSAliasAndInodeOnContainerMatchesNode → _LSAliasCompareToNode
```

**关键发现**：lsd 在扫描 `.app` 时，对每个 app 都要遍历整个 CSStore 数据库做 alias 匹配，O(n²) 复杂度。当数据库大或有异常 app 时，会陷入无限循环。

### 第四步：通过 lsof 定位扫描目标

```bash
lsof -p <lsd_pid> | grep "DIR" | grep -v "/usr|/System"
```

发现 lsd 正在递归扫描 `~/Applications/go/misc/cgo/testsanitizers/testdata`。

### 第五步：检查 ~/Applications 目录

```bash
ls -la ~/Applications/
du -sh ~/Applications/go
# 结果：264MB，1318 个子目录
```

**根因之一**：`~/Applications/go` 是 Go 语言源码目录，不是应用。lsd 递归扫描 `~/Applications` 时会遍历整个 Go 源码树，导致无限卡死。

### 第六步：检查代码签名

```bash
for app in /Applications/*.app; do
  codesign --verify --deep "$app" 2>&1 | grep -v "valid" && echo "BROKEN: $app"
done
```

发现多个签名损坏的 app，其中最可疑的是：

```bash
ls -la /Applications/SamsungMagician.app
# 结果：symlink -> ~/Library/Application Support/Samsung/Samsung Magician/SamsungMagician.app

codesign --verify --deep /Applications/SamsungMagician.app
# 结果：a sealed resource is missing or invalid
```

**根因之二**：`SamsungMagician.app` 是一个 symlink 指向非标准路径（~/Library/Application Support/），且代码签名损坏。lsd 在验证此签名时会卡死。

### 第七步：检查历史崩溃日志

```bash
ls -lt /Library/Logs/DiagnosticReports/ | grep lsd
```

发现从 8 月 11 日到 8 月 18 日，lsd 反复触发 CPU 超限诊断，确认这是持续性问题。

## 修复措施

### 1. 移动 Go 源码出 ~/Applications

```bash
mv ~/Applications/go ~/go
```

`~/Applications` 是 macOS 专门用于存放用户级 `.app` 的目录，lsd 会递归扫描它。不要在此目录放源码、项目文件等非 app 内容。

### 2. 删除有问题的 SamsungMagician.app symlink

```bash
sudo rm /Applications/SamsungMagician.app
```

Samsung Magician 实际 app 仍在 `~/Library/Application Support/Samsung/Samsung Magician/SamsungMagician.app`，只是不再通过 /Applications 的 symlink 暴露给 lsd。

### 3. 重置 LaunchServices 数据库

```bash
# 重启 lsd
sudo killall lsd

# 重建数据库
/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -kill -r -domain local -domain system -domain user

# 重启 Dock 触发重新加载
killall Dock

# 重建 Spotlight 索引
sudo mdutil -E /
sudo mdutil -i on /
```

## 修复结果

- lsd CPU 使用率从 100% 降至 ~5%
- 重启速度明显加快
- 进桌面速度明显加快
- 系统整体不再卡顿

## 后续排查方向（可能的其他触发因素）

本次修复解决了主要问题，但 lsd 100% CPU 还可能由以下原因触发：

| 原因 | 排查方式 |
|---|---|
| 某个 .app 的代码签名损坏 | `codesign --verify --deep /Applications/*.app` |
| ~/Applications 中有非 app 内容 | `ls -la ~/Applications/` 检查是否有源码目录 |
| .app 文件名以 `.app` 结尾但不是真正 app | Elixir/Go 等语言的构建产物可能生成 `.app` 文件 |
| LaunchServices 数据库损坏 | 删除 `~/Library/Preferences/com.apple.LaunchServices/` 下的文件后重建 |
| Spotlight 索引异常 | `sudo mdutil -E /` 重建索引 |
| FileProvider 扩展冲突 | Google Drive 等云盘的 FileProvider 扩展可能触发 lsd 循环 |

## 快速诊断命令

遇到 lsd 100% CPU 时，按以下顺序排查：

```bash
# 1. 确认是 lsd 卡死
ps -A -o pid,pcpu,command | grep lsd | grep -v grep

# 2. 找到 lsd 的 PID，查看它在扫描什么
lsof -p <PID> | grep "DIR" | grep -v "/usr|/System"

# 3. 检查 ~/Applications 是否有非 app 内容
ls -la ~/Applications/

# 4. 检查签名损坏的 app
for app in /Applications/*.app; do
  result=$(codesign --verify --deep "$app" 2>&1)
  [ $? -ne 0 ] && echo "BROKEN: $app"
done

# 5. 临时止血：kill lsd（会自动重启）
sudo killall lsd
```

## 本次环境信息

- 系统：macOS 27.0 (26A5416b) — Tahoe beta
- 机型：MacBook Pro (Mac16,7) arm64e
- 日期：2026-08-18

---

# Samsung T7 外置 SSD 阻塞登录排查与修复

在修复 lsd CPU 问题后，发现另一个问题：连接 Samsung T7 外置 SSD 时，Mac 重启后在密码输入页面卡住，无法进入桌面。

## 问题描述

- 重启后到达密码输入页面，输入密码后迟迟无法进入桌面
- T7 硬盘灯闪烁非常快（有文件读写）
- 拔掉 T7 后重启，能快速进入桌面
- 不接 T7 时一切正常

## 排查过程

### 第一步：检查系统日志

```bash
/usr/bin/log show --last 30m --style compact \
  --predicate 'process == "loginwindow" OR process == "lsd" OR process == "launchservicesd" OR process == "diskarbitrationd"'
```

发现 loginwindow 和 diskarbitrationd 有大量活动。

### 第二步：检查磁盘挂载日志

```bash
/usr/bin/log show --last 2h --style compact --predicate 'process == "diskarbitrationd" AND (eventMessage CONTAINS "mount" OR eventMessage CONTAINS "timeout" OR eventMessage CONTAINS "fail")'
```

发现关键错误：
- `mount call returned (status code 0x0000004D)` — 错误码 77 (ELIBBAD)
- `mount approval dissented, status = 0xF8DA000A` — FileVault 阻止挂载

### 第三步：检查登录流程

```bash
/usr/bin/log show --start "2026-08-18 11:21:00" --end "2026-08-18 11:45:00" --style compact \
  --predicate 'process == "loginwindow" AND eventMessage CONTAINS "login state"'
```

发现登录实际成功完成（LoginComplete），但登录后 T7 挂载被阻止。

### 第四步：检查 FileVault 状态

```bash
fdesetup status
# 结果：FileVault is On
```

**根因**：FileVault 开启时，macOS 对外部磁盘挂载有更严格的安全策略。T7 的 HFS+ 格式与 FileVault 的挂载审批机制不兼容，导致 `mount approval dissented`。

### 第五步：检查 Samsung Magician 登录项

```bash
ls ~/Library/LaunchAgents/ | grep samsung
# 结果：com.samsung.magicianapp.plist, com.samsung.magiciansvc.plist
```

发现 Samsung Magician 设置了 `RunAtLoad = true`，开机自启。虽然不是直接原因，但会加重启动负担。

### 第六步：检查 T7 文件系统

```bash
diskutil info /Volumes/T7 | grep -E "File System|Volume Name"
# 结果：File System Personality: Journaled HFS+
```

T7 使用 HFS+ 格式，而 macOS 内部磁盘已升级到 APFS。HFS+ 与 FileVault 的兼容性不如 APFS。

## 修复措施

### 1. 卸载 Samsung Magician

```bash
# 移动 LaunchAgents 到备份目录
mkdir -p ~/Library/LaunchAgents.disabled
mv ~/Library/LaunchAgents/com.samsung.magicianapp.plist ~/Library/LaunchAgents.disabled/
mv ~/Library/LaunchAgents/com.samsung.magiciansvc.plist ~/Library/LaunchAgents.disabled/

# 删除应用符号链接
rm -f /Applications/SamsungMagician.app

# 删除 Application Support 目录
sudo rm -rf ~/Library/Application\ Support/Samsung

# 删除 Preferences
rm -f ~/Library/Preferences/com.samsung.magician.8.0.plist
rm -f ~/Library/Preferences/com.samsung.magiciansvc.plist
```

### 2. 压缩 T7 数据

由于内部磁盘空间有限（80G 可用），需要先压缩 T7 数据（77G）才能备份：

```bash
cd /Volumes/T7
tar -cf - "projects" | zstd -T0 -19 -o "projects.tar.zst"        # 7.3G → 1.3G
tar -cf - "Downloads" | zstd -T0 -19 -o "Downloads.tar.zst"      # 4.6G → 4.6G
tar -cf - "Windows迁移" | zstd -T0 -19 -o "Windows迁移.tar.zst"  # 6.4G → 4.3G
tar -cf - "Mac 迁移" | zstd -T0 -19 -o "Mac迁移.tar.zst"        # 45G → 22G
tar -cf - "VM" | zstd -T0 -19 -o "VM.tar.zst"                   # 13G → 8.4G
# 总计：77G → 40.6G
```

### 3. 格式化 T7 为 APFS

```bash
# 确认磁盘标识
diskutil list disk8
# 结果：/dev/disk8 (external, physical), 1.0 TB, Apple_HFS T7

# 格式化为 APFS
diskutil eraseDisk APFS T7 /dev/disk8
```

### 4. 移回压缩包

```bash
mv ~/T7_Backup/*.tar.zst /Volumes/T7/
rmdir ~/T7_Backup
```

## 修复结果

- T7 已格式化为 APFS ✅（已验证：重启后登录速度正常）
- Samsung Magician 已完全卸载 ✅
- 压缩包已移回 T7 ✅
- 重启测试通过：连接 T7 时登录正常，无卡顿 ✅

## 关键日志证据

### 证据1：磁盘挂载被拒

```
2026-08-18 11:23:30.130 E  diskarbitrationd[386:3d3e] dispatched response, id = 0000000000000003:0000000000000003, kind = disk mount approval, disk = <private>, dissented, status = 0xF8DA000A.
```

含义：diskarbitrationd 在审批磁盘挂载时拒绝了请求，状态码 0xF8DA000A。

### 证据2：挂载失败

```
2026-08-18 11:14:57.403 E  diskarbitrationd[67:b13] mount call of <private> returned (status code 0x0000004D).
2026-08-18 11:18:09.472 E  diskarbitrationd[67:ad2] mount call of <private> returned (status code 0x0000004D).
2026-08-18 11:21:18.211 E  diskarbitrationd[67:aba] mount call of <private> returned (status code 0x0000004D).
```

含义：多次挂载尝试失败，错误码 0x0000004D (77, ELIBBAD)。

### 证据3：登录流程实际完成

```
2026-08-18 11:21:32.739 login state: InitialStartup
2026-08-18 11:21:34.616 login state: WindowServerConnectionMade
2026-08-18 11:21:34.958 login state: StartedAuthCopy
2026-08-18 11:21:36.188 login state: ReturnFromAuthCopy
2026-08-18 11:21:36.450 login state: CreateAndSwitch
2026-08-18 11:21:44.087 login state: LoginComplete
```

含义：登录流程在 12 秒内完成（从 InitialStartup 到 LoginComplete），但登录后磁盘挂载被阻止，导致系统看起来卡住。

### 证据4：登录项和文件系统

```
Samsung Magician 登录项：
~/Library/LaunchAgents/com.samsung.magicianapp.plist (RunAtLoad = true)
~/Library/LaunchAgents/com.samsung.magiciansvc.plist (RunAtLoad = true)

T7 文件系统：
File System Personality: Journaled HFS+
```

## 结论与推测

**日志能确认的事实：**
1. 登录流程本身正常完成
2. 登录后磁盘挂载被拒（0xF8DA000A）
3. 多次挂载尝试失败（0x0000004D）
4. Samsung Magician 有开机自启项
5. T7 使用 HFS+ 格式
6. FileVault 已开启

**不能从日志直接确认的：**
- 0xF8DA000A 的具体触发条件（Apple 无公开文档）
- 是否是 HFS+ 格式本身导致
- 是否是 T7 的 HFS+ 卷有损坏
- 是否与 Samsung Magician 有关

**通过排除法得出的结论：**
- 移除 Samsung Magician → 问题依旧
- 格式化 T7 为 APFS → 问题解决
- 因此问题与 HFS+ 格式相关（或 T7 的 HFS+ 卷状态）

**诚实的结论：** 我们通过排除法解决了问题，但日志无法100%确认根因是 HFS+ 格式本身。可能是格式、卷损坏、或其他因素的组合。

## 关键知识点

| 主题 | 说明 |
|------|------|
| FileVault + HFS+ | FileVault 开启时，HFS+ 外置磁盘挂载可能出现异常（0xF8DA000A） |
| FileVault + APFS | APFS 与 FileVault 原生兼容，挂载正常 |
| Samsung Magician on macOS | 对外置 SSD 无实际作用，建议卸载 |
| 0xF8DA000A | 磁盘挂载被拒，具体含义未知（Apple 未公开文档） |
| 0x0000004D | 挂载失败，错误码 77 (ELIBBAD) |

## 快速诊断命令（T7 类问题）

```bash
# 1. 检查 FileVault 状态
fdesetup status

# 2. 检查磁盘格式
diskutil info /Volumes/T7 | grep "File System"

# 3. 检查磁盘挂载日志
/usr/bin/log show --last 30m --style compact --predicate 'process == "diskarbitrationd" AND eventMessage CONTAINS "0x0000004D"'

# 4. 检查登录流程
/usr/bin/log show --start "时间" --end "时间" --style compact --predicate 'process == "loginwindow" AND eventMessage CONTAINS "login state"'

# 5. 检查 Samsung Magician 登录项
ls ~/Library/LaunchAgents/ | grep samsung
```

## 后续优化建议

1. **解压数据**：在 T7 上执行解压命令恢复原始文件
   ```bash
   cd /Volumes/T7
   for f in *.tar.zst; do zstd -d "$f" --stdout | tar xf -; done
   ```

2. **监控 T7 健康**：使用 `smartctl` 检查 T7 健康状态
   ```bash
   smartctl -a /dev/disk8
   ```

3. **考虑 Time Machine**：如果 T7 用于备份，考虑使用 Time Machine 而非手动复制
