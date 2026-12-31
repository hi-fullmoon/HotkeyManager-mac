# HotkeyManager for macOS

macOS 全局快捷键工具。按下快捷键即可启动、显示或隐藏指定应用，例如按 `⌘1` 呼出微信，再按一次将其隐藏。

使用 Swift、AppKit 和 Carbon 实现，无第三方依赖。应用常驻菜单栏，不显示 Dock 图标。

## 功能

- 为应用录制全局快捷键
- 启动、激活或隐藏目标应用
- 添加、移除及拖拽排序应用
- 配置文件热重载
- 暂停快捷键、开机自启
- 可选强制还原最小化窗口

## 要求

- macOS 13.0 或更高版本
- Swift 5.9 或兼容版本

## 构建与安装

```bash
./build.sh
open HotkeyManager.app
```

`build.sh` 会执行 Release 构建、组装应用并进行 ad-hoc 签名。长期使用可复制到应用程序目录：

```bash
ditto HotkeyManager.app /Applications/HotkeyManager.app
open /Applications/HotkeyManager.app
```

开发和测试：

```bash
swift run
swift test
```

## 使用

点击菜单栏闪电图标：

- **设置快捷键**：添加应用、录制快捷键、移除或拖拽排序
- **打开配置文件**：编辑 `~/.config/hotkeymanager/config.json`
- **暂停快捷键**：注销或恢复全部快捷键
- **强制还原最小化窗口**：使用辅助功能权限还原窗口
- **开启开机自启**：通过 macOS 登录项启动

## 配置

配置文件默认位于 `~/.config/hotkeymanager/config.json`；如果设置了绝对路径形式的 `XDG_CONFIG_HOME`，则位于 `$XDG_CONFIG_HOME/hotkeymanager/config.json`。首次启动时会自动创建目录和空配置并打开设置窗口。升级时如发现旧的 `~/.hotkeymanager.json`，会复制迁移有效配置并保留旧文件。也可以手工写入，例如：

```json
{
  "hotkeys": [
    { "key": "cmd+1", "bundleId": "com.tencent.xinWeChat" },
    { "key": "cmd+2", "bundleId": "com.google.Chrome" }
  ]
}
```

- `key`：以 `+` 分隔的组合键，例如 `cmd+1`、`ctrl+alt+a`
- `bundleId`：目标应用的 Bundle Identifier

每个应用只能保留一条配置，快捷键也不能重复。缺少字段、空 `bundleId`、非法键名或重复项都会被拒绝，运行中的快捷键会继续使用上一份有效配置。

支持 `ctrl`、`alt`、`shift`、`cmd` 修饰键，以及字母、数字、`F1`～`F15`、方向键和常用功能键。普通按键至少需要一个修饰键，功能键可以单独使用。

查询应用 Bundle Identifier：

```bash
osascript -e 'id of app "WeChat"'
```

配置保存后自动生效；JSON 格式错误时会保留上一份有效配置。

## 权限

- 常规快捷键和应用切换不需要辅助功能权限。
- 开启“强制还原最小化窗口”后，需要在“系统设置 → 隐私与安全性 → 辅助功能”中授权。
- 开机自启状态可在“系统设置 → 通用 → 登录项”中管理。

## 打包

构建 Universal 2（Apple Silicon + Intel）发布包：

```bash
./scripts/package-release.sh
```

产物位于 `dist/`，包含 ZIP 和对应的 SHA-256 校验文件。`HotkeyManager.app/` 和 `dist/` 已加入 `.gitignore`。

## 自动构建与发布

GitHub Actions 会在以下情况运行：

- Pull Request 和 `main` 分支提交：运行测试，并保留 14 天的 Universal 2 构建产物。
- **方式一：GitHub Actions 页面一键发布**（推荐）：在仓库的 **Actions → Build and Release → Run workflow** 中选择 `main` 分支，将 `mode` 设为 `release`、填写 `version`（如 `1.0.0`、`major`、`minor`、`patch` 或 `1.0.0-rc.1`），即可先完成测试、构建与校验，通过后再自动更新 `Info.plist` 与 `CHANGELOG.md`、推送提交与标签并发布 GitHub Release。
- **方式二：本地推送标签发布**：
  - 推送 `vX.Y.Z` 标签：构建后创建 GitHub Release，上传 ZIP 和 SHA-256 文件，并使用对应 changelog 作为发布说明。
  - 推送 `vX.Y.Z-suffix` 标签：例如 `v1.0.0-rc.1`，发布为 pre-release。

无论采用哪种方式，发布前都应先在 `CHANGELOG.md` 的 `[Unreleased]` 段落记录变更。若采用本地推送标签发布：

```bash
# 先把本次变更写入 CHANGELOG.md 的 [Unreleased]
# 再使用 patch、minor、major 或直接指定版本号
./scripts/bump-version.sh 1.0.0

git add Resources/Info.plist CHANGELOG.md
git commit -m "chore: bump version to 1.0.0"
git tag v1.0.0
git push origin main v1.0.0
```

`bump-version.sh` 会将 `[Unreleased]` 归档为带日期的新版本，并默认将 `CFBundleVersion` 加 1。可使用 `--build-number N` 指定构建号、`--keep-build-number` 保持不变，或使用 `--date YYYY-MM-DD` 指定归档日期。执行前可加 `--dry-run` 预览结果。

工作流会校验标签与 `Info.plist` 版本一致，避免误发版本。当前自动产物采用 ad-hoc 签名，GitHub Release 页面会自动附带首次打开指引与 SHA-256 校验值；首次打开如遇系统安全提示，可在 **系统设置 → 隐私与安全性** 点击“仍要打开”，或在终端执行 `xattr -dr com.apple.quarantine /Applications/HotkeyManager.app`。如需绕过 Gatekeeper 警告，还需配置 Apple Developer ID 签名与公证。
