# AGENTS.md

本文件适用于 LightMonitor仓库的所有开发、维护及发布任务。

## 项目约定

- 项目是 macOS 菜单栏监控工具，使用 Swift、SwiftUI、AppKit 和 C，最低支持 macOS 26.0（Tahoe），使用系统原生 Liquid Glass，仅支持 Apple M 系列芯片（`arm64`）。本地调试、测试和发布只构建 `arm64`。
- 保持轻量：优先使用系统原生 API，不无故增加第三方依赖、常驻线程、轮询任务或采样开销。
- 遵循现有代码结构，尽量最小化改动，不进行与任务无关的重构。
- UI 跟随 macOS 系统浅色、深色及自动外观；修改界面时同时检查两种配色及文字可读性。
- 修改采样、磁盘扫描或卸载嗅探逻辑时，检查后台资源开销和文件操作安全性；删除残留必须由用户明确选择，并移入废纸篓。

## 开发检查

- [ ] 检查改动范围与现有实现，避免引入无关变更。
- [ ] 在 macOS 上运行 `./build.sh`，确认只生成 `arm64` 可执行文件；涉及 UI 或交互时实际启动应用检查。
- [ ] 用户可见功能、配置、安装或使用方式变化时同步更新 `README.md`；界面明显变化时同步更新 `docs/screenshots/` 中对应截图。
- [ ] 无法执行的编译、测试或运行检查必须明确说明，不得将未执行的验证标记为通过。

## 版本发布检查清单

以下检查适用于每次准备正式 Release，不要求普通功能提交都增加版本号。

### 发布前

- [ ] 更新 `Info.plist` 的 `CFBundleShortVersionString`（例如 `1.0.2` → `1.0.3`）。
- [ ] 递增 `Info.plist` 的 `CFBundleVersion`（构建号，例如 `3` → `4`）。
- [ ] 检查并更新 `README.md` 中的版本下载地址、发布说明链接及显式版本号示例。使用 `/releases/latest` 的固定入口无需随版本改写；如有指向具体版本的下载地址，必须更新为目标版本，避免遗留旧链接。
- [ ] 在 `docs/releases/X.Y.Z.md` 整理本次 Release 更新说明，包含用户可见的功能、修复、系统要求和安装提示。
- [ ] 确认版本号、Git Tag（`vX.Y.Z`）和发布包名（`LightMonitor-X.Y.Z-macOS-arm64.zip`）完全一致，且目标 Tag / Release 不与已有版本冲突。
- [ ] 确认 PR 的 GitHub Actions 构建成功，可执行文件的架构列表只有 `arm64`，签名校验通过。
- [ ] 正式更新包必须具有 Ed25519 签名（`.zip.sig`），应用内置的 `UpdatePublicKey.txt` 必须与发布私钥匹配；不得在仓库中提交私钥，不得绕过签名校验。
- [ ] 自动更新涉及下载、签名、替换、重启、回滚时，验证正常安装、篡改包、错误签名、权限不足和启动失败；未完成本机验证不得宣称已通过。
- [ ] 如改动涉及界面，检查系统浅色、深色以及运行期间切换外观；如涉及更新检查，验证应用能正确读取自身版本并判断新版本。

### 发布及发布后

- [ ] 正式发布只从已验证且合入 main 的代码进行，可用匹配版本的 `release: vX.Y.Z` 合并提交标题触发，或手动推送对应 Tag；未获得明确发布指令时，不自动推送 Tag、创建正式 Release 或合并 PR。
- [ ] 检查 `.github/workflows/release.yml` 的构建和发布任务均成功。
- [ ] 确认 GitHub Release 包含正确的 arm64 ZIP、版本号、更新说明及安装提示（当前采用 ad-hoc 签名，未经 Apple 公证）。
- [ ] 确认 README 下载入口可访问正确版本；解压发布包后检查应用版本和启动情况，并验证应用内「检查更新」功能。

## 构建命令

```sh
# Apple M 系列（arm64），本地调试和发布使用同一构建目标
./build.sh
test "$(xcrun lipo -archs build/LightMonitor.app/Contents/MacOS/LightMonitor)" = arm64
codesign --verify --strict "build/LightMonitor.app"
open "build/LightMonitor.app"
```

GitHub Actions 配置位于 `.github/workflows/release.yml`：PR 和手动触发仅构建测试产物；推送版本 Tag 或使用匹配版本的发布标题合入 main 才发布正式 Release。发布权限应仅授予发布任务，不在仓库中提交 Token、证书或其他密钥。
