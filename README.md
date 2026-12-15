# LightMonitor

**[下载LightMonitor最新版（macOS 通用版 ZIP）](https://github.com/nil-pointer-panic/LightMonitor/releases/latest)**

适用于运行 macOS 14 或更高版本的 Apple 芯片和 Intel Mac。

1. 双击下载的 ZIP 文件解压，将「LightMonitor.app」拖入「应用程序」文件夹。
   从旧版升级时，先退出「轻监控」，再将旧的 `轻监控.app` 移出「应用程序」，避免同时保留两份。
2. 从「应用程序」打开「LightMonitor」，点击菜单栏上的 CPU 或网速读数即可展开面板。

首次打开时若系统提示无法验证开发者，请参阅[发布说明](https://github.com/nil-pointer-panic/LightMonitor/releases/latest)。

LightMonitor是一款 macOS 菜单栏工具。菜单栏显示 CPU 使用率、内存压力指示灯和实时上下行速度。点击它可以查看硬件读数、应用占用排行和最近一分钟的网速曲线。点击面板右上角的外观图标可依次切换「自动 → 深色 → 浅色」。默认自动跟随 macOS，手动选择只作用于面板，重启后仍保留。面板在菜单栏下方留出 4 pt 间距，顶部为平直的圆角边缘。浅色采用近白色，深色采用中性石墨色。展开后先显示整机 CPU、内存压力、上下行和近一分钟网速，随后是应用排行；磁盘、温度、风扇与卸载嗅探在列表下方。温度与风扇均不可读时不显示传感器行。macOS 26 及以上在标题栏使用原生 Liquid Glass，macOS 14/15 以磨砂材质回退；列表始终使用实色背景。开启系统「降低透明度」时标题栏也使用不透明背景。面板支持滚轮与触控板滚动，但不显示滚动条；重新展开时从顶部开始。

## 界面预览

面板截图来自 GitHub Actions 的 macOS 26 虚拟机。彩色背景用于展示玻璃透色，温度和风扇显示「—」表示该机器未提供读数。

**菜单栏**

![菜单栏中的 CPU 使用率、内存压力色点和上下行网速](docs/screenshots/menu-bar.png)

**菜单栏展开后的浅色与深色面板**

| 浅色 | 深色 |
| --- | --- |
| <img src="docs/screenshots/monitor-panel.png" alt="白色面板中的系统指标、网速曲线和应用排行" width="340"> | <img src="docs/screenshots/monitor-panel-dark.png" alt="石墨色面板中的系统指标、网速曲线和应用排行" width="340"> |

## 检查更新

点击面板底部的「检查更新」可查询 GitHub 最新正式版本。自 1.0.3 起，发现具有有效更新签名的新版时，可点击单独一行的「安装更新」按钮，下载并验证更新包后自动退出、替换并重启应用。已发现的新版会持续提示，重开面板或重启应用仍会显示。点「×」关闭该版本的提醒，发现更高版本时再提示。旧版在新版确认启动前保留；替换或打开应用失败时尝试恢复旧版。启动未确认时保留备份，供手动恢复。

应用须位于 `/Applications` 或 `~/Applications` 且当前用户具有写入权限。旧版、未配置更新公钥的本地构建、不含签名的版本或权限不足时，仍提供「前往下载」入口。签名验证失败时拒绝安装，不移除系统安全隔离属性，也不申请管理员权限。1.0.2 及更早的版本需先手动升级。

## 构建与运行

需要 macOS 14 或更高版本，以及包含 Swift、Clang 和 macOS SDK 的 Xcode 或 Xcode Command Line Tools。使用 macOS 26 SDK 构建会启用 Liquid Glass，旧 SDK 构建则使用磨砂材质。在仓库根目录运行以下命令。

```sh
./build.sh
open "build/LightMonitor.app"
```

构建脚本默认编译本机架构并签名。启动后，从菜单栏打开面板，右下角的电源按钮可退出应用。

如需本地构建同时支持 Apple 芯片和 Intel Mac 的通用版：

```sh
./build.sh "build/LightMonitor.app" universal
```

## 自动构建与发布

[GitHub Actions](https://github.com/nil-pointer-panic/LightMonitor/actions) 会在提交指向 main 的 PR 时构建通用版 ZIP，供测试下载，也可在 Actions 页面手动运行构建。正式 Release 由版本 Tag 或符合下文规则的主干发布提交触发。

发布前更新 `Info.plist` 的 `CFBundleShortVersionString`（例如 1.0.19）和递增的 `CFBundleVersion`。PR 构建通过后，使用 `release: v1.0.19` 作为合并提交标题，可从 main 在 GitHub Actions 自动签名、创建 Tag 并发布，无需本机推送。也保留原有手动推送 Tag 的方式：

```sh
git switch main
git pull --ff-only origin main
git tag v1.0.19
git push origin v1.0.19
```

工作流会核对 Tag 与应用版本一致，编译 arm64 和 x86_64，合并并验证架构，执行 ad-hoc 签名并生成 ZIP，然后使用 Ed25519 私钥生成独立的 `.zip.sig` 更新签名，最后上传到 GitHub Release。应用尚未经过 Apple 公证。

### 首次配置更新签名（仅维护者）

在 macOS 的项目目录执行一次：

```sh
./scripts/update-signing.sh generate "$HOME/.lightmonitor-update-key" UpdatePublicKey.txt
gh secret set LIGHTMONITOR_UPDATE_PRIVATE_KEY < "$HOME/.lightmonitor-update-key"
git add UpdatePublicKey.txt
git commit -m "chore: configure trusted update public key"
```

也可在仓库 Settings → Secrets and variables → Actions 中手动添加 `LIGHTMONITOR_UPDATE_PRIVATE_KEY`，值为私钥文件中的 Base64 文本。只提交公钥文件，私钥须在仓库之外安全保存并备份。后续版本继续使用同一密钥；不可随意替换公钥，否则已安装版本无法验证更新。发布工作流缺少密钥或密钥不匹配时会失败，不生成未签名的正式 Release。无需额外配置个人访问令牌，发布任务使用 GitHub 提供的临时令牌。

`./scripts/update-signing.sh self-test` 可测试有效签名、错误公钥及篡改文件。

## 监控指标

| 指标 | 显示内容 | 更新方式 |
| --- | --- | --- |
| CPU 与内存压力 | 整机 CPU 使用率，以及表示系统内存压力的彩色圆点 | 面板收起时每 5 秒，展开时每 2 秒 |
| 温度与风扇 | CPU 温度和风扇转速，可用读数取决于机型和传感器；M1 系列优先读取 CPU 核心传感器，无法读取时回退到 SMC | 展开系统监控面板时读取 |
| 网络 | Wi-Fi 和以太网接口的总上传、下载速度 | 每 2 秒采样一次 |
| 磁盘容量 | 当前用户主目录所在卷的总容量、可用空间与占用比例 | 默认每 24 小时，可选 1 小时、12 小时、24 小时或仅手动刷新 |

在「应用占用」中切换 CPU、内存和磁盘排行。分段按钮以蓝色文字和淡蓝底表示选中，列表用细分割线而非交替底色。打开面板或点击底栏时，当前选项保持相同的配色。CPU 百分比按整机算力计算。打开时短暂采样；仅保留 5 秒内的 CPU 榜单读数，过期时显示「—」，直到新数据就绪。面板打开时应用 CPU 排行约每 4 秒刷新，菜单栏采样频率不变。内存可切换为实际用量或占物理内存的百分比。CPU 和内存排行先合计同一应用及其可归属的子进程，再各自排序，只在对应页面可见时统计。磁盘排行显示应用安装包的大小，可点击「重算安装包」更新。三个榜单默认显示前 10，可分别切到「全部」并记住选择；切换范围不会重新采样或扫描。CPU 榜优先显示 CPU 百分比并附带内存占比；内存榜优先显示内存用量或百分比，并附带 CPU 百分比。要查看未归属于应用的进程，可打开「活动监视器」。

## 卸载残留

开启「卸载嗅探」后，将应用从 `/Applications` 或 `~/Applications` 移到废纸篓，LightMonitor 会在短暂等待后复查安装状态，再按应用标识查找当前用户资源库中的缓存、偏好设置等残留。后台只在目录变化、待确认项到期或两分钟兜底检查时重建应用清单。

发现匹配项时，菜单栏悬停提示和面板「本机详情」中的「卸载嗅探」显示待确认数量，不自动弹窗。点开「卸载嗅探」可查看文件路径。可以逐项勾选，也可以点击「全选」。选择「保留」会忽略所选项目并保留原文件。选择「删除」会把所选项目移到废纸篓。未勾选的项目继续留在待确认列表中。
