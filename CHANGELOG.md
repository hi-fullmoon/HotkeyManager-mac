# Changelog

本项目的重要变更都会记录在此文件中。格式参考 Keep a Changelog，版本号遵循 Semantic Versioning。

## [Unreleased]

## [1.0.0] - 2026-12-31

### Changed

- 重新设计设置快捷键窗口界面，改用纯 AppKit 实现并优化内存占用。
- 升级 GitHub Actions 发布流水线，支持在 Actions 页面一键触发版本升级、打标与发布，并在 Release 说明中自动附带首次打开指引与 SHA-256 校验信息。

## [0.2.0] - 2026-08-28

### Added

- 新增 GitHub Actions，自动测试、构建 Universal 2 产物并发布 GitHub Release。
- 新增版本递增、changelog 归档与发布包构建脚本。
- 新增配置结构校验、热键注册回滚与核心状态机测试。

### Changed

- 首次启动改为空配置并自动打开设置窗口，不再预占 `⌘1`～`⌘5`。
- 配置文件迁移到 `$XDG_CONFIG_HOME/hotkeymanager/config.json`（默认 `~/.config/hotkeymanager/config.json`），并兼容迁移旧配置。
- 通知权限改为首次需要发送提示时再请求。
- 应用构建改为完成编译、签名和校验后再替换旧产物。

### Fixed

- 修复录制结束可能错误解除用户主动暂停的问题。
- 修复配置文件删除后重新创建时不会立即热重载的问题。
- 修复拖拽期间配置重排可能移动错误应用的问题。

## [0.1.0] - 2026-08-22

### Added

- 新增 macOS 全局快捷键录制、注册与管理。
- 支持启动、激活或隐藏目标应用。
- 新增菜单栏快捷键设置界面和拖拽排序。
- 支持配置文件热重载、暂停快捷键和开机自启。
- 支持可选的强制还原最小化窗口。
