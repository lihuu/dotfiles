# macOS 磁盘空间回收手册

记录一次完整的「Mac 内置盘空间回收」流程，可按本文档直接复用。所有操作均在用户态完成，不涉及 sudo（OrbStack VM 内清理除外），破坏性操作前都会先确认对应进程已退出。

## 适用场景

- 内置盘可用空间告急（如可用 < 20%），需要腾出空间
- 想在「不重装、不丢配置、不影响正在跑的构建」前提下回收空间
- 周期性维护：每隔几个月跑一遍，控制缓存类目录的膨胀

## 核心原则：先分类，再动手

磁盘上的大目录分四类，清理策略不同，**不要一刀切**：

| 类别 | 例子 | 策略 |
|---|---|---|
| 纯缓存（删了自动重建） | npm/gradle/maven 缓存、JetBrains index、Xcode DeviceSupport、apt 缓存 | 可删，下次构建/使用自动重建 |
| 垃圾残留（不会再生成） | 更新器旧安装包、一次性迁移备份、插件 zip 留档 | 直接删，永久回收 |
| 环境/运行时/模型 | Android SDK、OrbStack VM、LM Studio 模型、nightly Rust | 需确认「还用不用」，不用才删 |
| 应用数据/用户数据 | 印象笔记、飞书、微信容器、`~/git`、`~/MyFiles` | 不动，或走应用内清理 |

---

## 第一步：磁盘体检（定位大头）

先看整体，再逐层下钻。**不要急着删，先搞清楚每个大目录里到底是什么。**

```bash
# 整体可用空间
df -h /

# 用户目录各主要目录占用
du -sh ~/Library/Application\ Support ~/Library/Caches ~/Library/Developer \
       ~/Downloads ~/Documents ~/.Trash ~/.gradle ~/.npm ~/.m2 ~/.cargo ~/.rustup \
       ~/.cache ~/.local ~/OrbStack ~/git ~/MyFiles 2>/dev/null | sort -hr

# 对最大头逐层下钻，例如：
du -sh ~/Library/Caches/* 2>/dev/null | sort -hr | head -15
du -sh ~/.gradle/caches/* 2>/dev/null | sort -hr
du -sh ~/.npm/_cacache/* 2>/dev/null | sort -hr
```

> 关键：用 `du -sh <dir>/* | sort -hr` 层层下钻，直到看清「这个大目录里到底是哪些具体内容占空间」，再判断能不能清。例如 Gradle 的 13G transforms 拆开发现是同一份 IDEA SDK 被解压了 3 份——那就只删重复副本，不是全删。

---

## 第二步：确认无构建/进程在跑（删缓存前必做）

缓存类目录在构建/IDE 运行时会被读写，**中途删可能损坏那次构建**。删前先确认：

```bash
# Gradle daemon / node / IDE 进程
pgrep -fl "GradleDaemon\|gradle\|node\|npm" | grep -v pgrep
pgrep -fl "idea\|webstorm\|rustrover\|datagrip\|pycharm\|JetBrains" | grep -v pgrep
```

- 上述为空 → 可安全删 Gradle/JetBrains/npm 缓存
- 有进程在跑 → 等构建/IDE 退出再删

---

## 第三步：清理操作（按类别，附预计回收量）

> 下面每项都标注「是什么 / 能不能清 / 命令 / 注意」。预计回收量为本次实测值，仅供参考。

### A. npm 缓存 —— 已外置到 SDCard（一次性配置，见第六节）

npm 缓存是纯下载缓存，运行中的 node 项目用的是 `node_modules/`，跟缓存无关。本次把缓存迁到 SD 卡并配了动态兜底，详见第六节。日常不再需要手动清。

如果只想一次性清理（不外置）：

```bash
npm cache clean --force
```

### B. Gradle 缓存去重（~9G）

`~/.gradle/caches` 里 `9.6.0/transforms` 存的是依赖解压产物，IntelliJ 插件构建会把整份 IDEA SDK（约 4G）解压多份。去重思路：**保留最近在用的 1 份，删重复副本和旧 Gradle 版本缓存。**

```bash
# 1. 查看各 transform 副本大小与修改时间
du -sh ~/.gradle/caches/9.6.0/transforms/* 2>/dev/null | sort -hr | head
# 每个 transform 目录的最后修改时间（最近用的保留）
for h in <哈希1> <哈希2> <哈希3>; do
  stat -f '%Sm %N' -t '%Y-%m-%d %H:%M' ~/.gradle/caches/9.6.0/transforms/$h
done
# 比对几份是否字节级相同（取同一路径文件算 md5）
md5 -q ~/.gradle/caches/9.6.0/transforms/<哈希>/transformed/idea-*/plugins/gradle-plugin/lib/gradle-api-*.jar

# 2. 删重复副本（保留修改时间最近的那份）+ 旧 Gradle 版本缓存
rm -rf ~/.gradle/caches/9.6.0/transforms/<旧哈希1> ~/.gradle/caches/9.6.0/transforms/<旧哈希2>
rm -rf ~/.gradle/caches/9.1.0 ~/.gradle/caches/9.3.0   # 旧版本残留
```

> 注意：Gradle transform 按输入指纹寻址，删掉某指纹副本后，若下次构建恰好需要该指纹，会自动从原始 dmg 重新解压一次（一次性几分钟）。所以删重复是安全的，最坏只是某次构建多花几分钟。

### C. Maven 旧版本去重（~1.3G）

`~/.m2/repository` 按 `groupId/artifactId/version/` 平铺，同一 artifact 常存多个版本。去重思路：**每个 artifact 只保留最近使用的一个版本，删其余旧版本。** Maven 是纯缓存，被删的旧版本下次有项目用到会自动重下那一个。

```bash
# 一键去重脚本：保留每 artifact 最新版本，删其余
repo=~/.m2/repository
: > /tmp/mvnver.txt
while IFS= read -r pom; do
  vd=$(dirname "$pom"); art=$(dirname "$vd"); mt=$(stat -f '%m' "$vd" 2>/dev/null)
  [ -n "$mt" ] && printf '%s|%s|%s\n' "$mt" "$art" "$vd"
done < <(find "$repo" -type f -name "*.pom") > /tmp/mvnver.txt
awk -F'|' '{ if (!($2 in latest) || $1+0 > latest[$2]) latest[$2]=$1+0; keep[$2]=$3 }
     END { for (a in latest) print keep[a] }' /tmp/mvnver.txt | sort > /tmp/mvnkeep.txt
cut -d'|' -f3 /tmp/mvnver.txt | sort | comm -23 - /tmp/mvnkeep.txt > /tmp/mvndel.txt
while IFS= read -r vd; do rm -rf "$vd"; done < /tmp/mvndel.txt
rm -f /tmp/mvnver.txt /tmp/mvnkeep.txt /tmp/mvndel.txt
```

> 想更彻底（回收全部约 3G）：`rm -rf ~/.m2/repository`，下次 Maven 构建重新下载当前项目所需依赖。`settings.xml`/`toolchains.xml` 是配置，不要删。

### D. Android SDK 旧版本 + AVD（~9G）

```bash
# 查看各组件已装版本
ls ~/Library/Android/sdk/build-tools/        # 多个 build-tools 版本
ls ~/Library/Android/sdk/platforms/         # android-33/34/35/36...
du -sh ~/Library/Android/sdk/system-images/*/*/*  # system-image 各版本

# 删旧版本，只保留最新（举例）
rm -rf ~/Library/Android/sdk/build-tools/34.0.0 ~/Library/Android/sdk/build-tools/35.0.0
rm -rf ~/Library/Android/sdk/platforms/android-33 ~/Library/Android/sdk/platforms/android-34
rm -rf ~/Library/Android/sdk/system-images/android-36   # 保留 android-36.1
rm -rf ~/Library/Android/sdk/sources                   # SDK 源码（可选）

# 删 AVD 模拟器实例（以后在 Device Manager 重建）
rm -rf ~/.android/avd/<AVD名>.avd ~/.android/avd/<AVD名>.ini
```

> 注意：删掉的旧 build-tools/platforms，若某项目 Gradle 钉了对应 `compileSdk`/`buildToolsVersion`，下次同步时 Android Gradle Plugin 会自动重下。NDK（单一版本）和 emulator 引擎保留。

### E. Docker 未使用镜像（~195M）

```bash
# 列出所有容器与镜像，区分在用/未用
docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
docker images --format 'table {{.Repository}}:{{.Tag}}\t{{.Size}}'

# 删未被任何容器使用的镜像（一条命令清所有未使用镜像）
docker image prune -a
# 或精确删
docker image rm <repo:tag> <repo:tag>
```

> 注意：`testcontainers/ryuk`、`toxiproxy` 是测试框架自动拉的辅助镜像，删了下次跑测试自动重下。运行中容器的镜像不要删。

### F. 垃圾残留（更新器旧包 / 插件 zip / 迁移备份，~3.7G）

这些是「更新完就废弃的安装包」「一次性迁移备份」，删了不会再生成：

```bash
# 桌面应用更新器残留旧包
rm -rf ~/Library/Caches/@zcodedesktop-updater
rm -rf ~/Library/Caches/@opencode-aidesktop-updater
rm -rf ~/Library/Caches/com.google.antigravity
rm -rf ~/Library/Caches/com.workbuddy.workbuddy.BundleMigration

# Application Support 里的更新器旧包
rm -rf ~/Library/Application\ Support/Caches/pixso-updater
rm -rf ~/Library/Application\ Support/Caches/apifox-updater
rm -rf ~/Library/Application\ Support/Caches/quark-cloud-drive-updater

# JetBrains 插件 zip 留档（插件已装好，zip 是下载缓存，需先关 IDE）
for d in ~/Library/Caches/JetBrains/*/plugins; do rm -rf "$d"; done

# Homebrew 下载缓存与旧版本
brew cleanup -s
```

### G. OrbStack VM 内部清理（~2G，需进 VM 用 root）

VM 文件系统里 root 所属的文件（apt 缓存、journal）从宿主侧删不动，要用 `orb` 进 VM 清理。VM 需在停止状态或运行中均可（运行中清理更安全）。

```bash
# 进 VM 用 root 清理 apt 缓存 + journal（VM 会自动启动）
orb -m <机器名> -u root apt clean
orb -m <机器名> -u root journalctl --vacuum-size=50M
# 删 VM 内 ~/ 下的 .deb 安装包残留（用户所有，可直接 rm）
orb -m <机器名> rm -f ~/./*.deb

# 用完后停掉 VM（恢复原状态）
orbctl stop <机器名>
```

> 保留项：VM 内的 Go 构建缓存（`~/.cache/go-build`）和模块缓存（`~/go/pkg`）能加速下次构建，不急用空间时建议留着；想最大化回收再删（下次 Go 构建会重新编译/下载）。

### H. LM Studio 数据（~6.3G）

`~/.lmstudio` 是数据目录，删了 `/Applications/LM Studio.app` 会在下次打开时自动重建、重新下载后端和模型。

```bash
# 确认 app 没在运行，然后删整个数据目录
pgrep -fl "LM Studio\|lmstudio\|lms"   # 应为空
rm -rf ~/.lmstudio
```

---

## 第四步：可清但本次保留的（按需选用）

| 项 | 大小 | 说明 |
|---|---|---|
| JetBrains `index`/`caches` | ~10G | 纯缓存，IDE 内「File → Invalidate Caches」或关 IDE 后 `rm -rf ~/Library/Caches/JetBrains` 重建 |
| Xcode `iOS DeviceSupport` | 6.5G | 真机调试符号，不连该真机可删，连真机时 Xcode 重新拉取 |
| JetBrains `LocalHistory` | 各 ~200M | 文件改动历史，删了丢失本地回退能力，谨慎 |
| nightly Rust 工具链 | ~1.3G | 不用 nightly 可 `rustup toolchain uninstall nightly-aarch64-apple-darwin` |

---

## 第五步：不要碰的（应用数据 / 用户数据）

| 项 | 处理方式 |
|---|---|
| 印象笔记 `~/Library/Application Support/com.yinxiang.Mac` | 应用内清理 |
| 飞书 `~/Library/Application Support/LarkShell` | 应用内清理 |
| 微信 `com.apple.container`（系统容器框架管理） | 微信「设置→存储空间」清，别直接 rm |
| `~/git`、`~/MyFiles` | 用户源码/文件，自行甄别 |

---

## 第六节：npm 缓存外置到 SD 卡 + 动态兜底（一次性配置）

npm 缓存是纯下载缓存，适合放到基本不拔的内置 SD 卡上省内置盘空间。用「动态兜底」：SD 卡在位用 SD 卡，不在位自动回退本地，避免拔卡时 `npm install` 报错。

已在 `zsh/macos/zshrc.d/30-env.zsh` 配置：

```zsh
# npm 缓存：SD 卡在位则用 SD 卡（省内置盘空间），不在位则回退本地（保证 install 不报错）
# 用 env var 而非 npmrc，以便每次开 shell 动态判断 SD 卡是否挂载
if [ -d /Volumes/SDCard ] && [ -w /Volumes/SDCard ]; then
  mkdir -p /Volumes/SDCard/npm-cache
  export npm_config_cache=/Volumes/SDCard/npm-cache
else
  export npm_config_cache=$HOME/.npm
fi
```

> 选择 SD 卡而非 T7 的原因：SD 卡插内置槽基本不拔，不会触发断开报错；T7 是 USB 外置、可能被拔，且本次会话中 T7 多次掉线、隐私授权失效后从这个进程写不进去。SD 卡顺序读写约 100MB/s，对 npm 下载缓存够用（install 大头是网络下载 + 解压到 node_modules）。

---

## 长期维护建议

缓存类目录会随使用再次膨胀（「打地鼠」效应）。要长期稳定，可选：

1. **定期修剪而非全删**：例如 Gradle 只删旧 transform 副本和旧版本缓存，保留当前在用的；Maven 只删旧版本。这样不影响下次构建速度。
2. **定期跑本手册的体检步骤**，发现某类缓存膨胀就针对性清理。
3. **可做成 cron 自动化**（本次未做）：例如每周清一次超过 N 天没碰过的 opencode canary 旧版本、Gradle 旧 transform 副本。

---

## 本次实测回收记录（2026-08-16）

| 操作 | 回收 |
|---|---|
| Android SDK 旧版本 + AVD | ~9G |
| Docker 未使用镜像 | ~195M |
| npm 旧缓存 + 搬 SDCard（动态兜底） | 6.4G |
| 垃圾缓存（更新器/插件 zip/WorkBuddy/brew） | ~2G |
| Gradle 去重 + 旧版本缓存 | ~9G |
| Maven 旧版本去重 | ~1.3G |
| OrbStack VM（apt/日志/.deb） | ~2G |
| LM Studio 数据 | 6.3G |
| **合计** | **~36G** |

可用空间：20G → 75G。保留未动：JetBrains index、Xcode DeviceSupport、nightly Rust、Claude 沙箱 VM、OrbStack VM 本体、应用数据、用户数据。