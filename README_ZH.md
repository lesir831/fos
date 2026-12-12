<img src="Resources/AppIcon/AppIcon.iconset/icon_256x256.png" width="112" height="112" alt="FOS 应用图标">

# FOS — Fast Open Save

[English](README.md) | 简体中文

一款原生 macOS（仅支持 Apple Silicon `arm64`）AppKit 效率工具，灵感来自 Windows 平台 Listary 的「打开/保存对话框快捷跳转栏」。每当 macOS 弹出「打开」或「保存」面板时，FOS 会自动在对话框下方贴附一条轻量、可实时搜索的快捷跳转栏，让你一键过滤并跳转到 **Finder（访达）**、**Bloom** 和 **QSpace** 中当前打开的文件夹，以及你收藏的常用目录和最近访问的文件夹。

- **当前版本**：`1.1.3`
- **Bundle ID**：`net.lesir.fos`
- **芯片架构**：仅支持 Apple Silicon（`arm64`，不包含 `x86_64`）
- **UI 技术栈**：纯指令式 AppKit（`NSPanel`、`NSViewController`、`NSTableView`、`NSVisualEffectView`、`NSStatusItem`）——无 SwiftUI
- **最低系统要求**：macOS 14.0+

---

## 核心特性

- **自动贴附打开/保存对话框**：通过 macOS 辅助功能（Accessibility）实时监测系统打开/保存面板（包括沙盒应用的 Powerbox XPC 面板），并将悬浮快捷跳转栏精准停靠在对话框下方。
- **实时同步文件管理器路径**：实时读取 **Finder（访达）**、**Bloom** 与 **QSpace / QSpace Pro** 中当前打开的窗口与标签页路径。
- **模糊搜索与来源筛选**：直接输入即可模糊匹配目录名与完整路径，支持按来源快速筛选，按 `↵` 立即跳转。
- **收藏夹与键盘优先交互**：
  - `⌃⌥G`（可在偏好设置中自定义）：聚焦或切换快捷跳转栏
  - `↵`：将当前打开/保存对话框跳转到选中目录
  - `⌘D`：收藏 / 取消收藏选中目录
  - `Esc`：关闭快捷跳转栏
- **原生偏好设置与菜单栏控制**：支持开机自启、自定义呼出快捷键、快捷栏宽度模式（跟随对话框宽度 / 紧凑 460pt / 宽屏 640pt）、垂直偏移调节、最大显示行数、文件管理器开关与收藏夹管理。
- **极低内存占用**：纯 AppKit 实现，结合独立 Helper 进程隔离与偏好设置窗口懒加载，关闭窗口后主动释放内存。

---

## 支持的文件管理器

| 来源 | 已验证的 Bundle Identifier |
| --- | --- |
| Finder（访达） | `com.apple.finder` |
| Bloom | `com.asiafu.Bloom` |
| QSpace / QSpace Pro | `com.jinghaoshe.qspace.pro`, `com.jinghaoshe.qspace` |

---

## 安装方式

1. 下载 [FOS-1.1.3-arm64.dmg](https://github.com/lesir831/fos/releases/download/v1.1.3/FOS-1.1.3-arm64.dmg)。
2. 双击打开 `.dmg` 镜像，将 **FOS.app** 拖入 **Applications（应用程序）** 文件夹。
3. 启动 **FOS**（应用常驻顶部菜单栏），按提示授予所需系统权限即可使用。

> 发布的 DMG 安装包已使用 **Developer ID Application** 证书签名、开启 Hardened Runtime，并完成 **Apple 公证（Notarization）与票据装订（Stapled）**。

---

## 所需权限

FOS 以非沙盒模式分发（`Resources/FOS.entitlements`：`com.apple.security.app-sandbox = false`、`com.apple.security.automation.apple-events = true`）并启用 Hardened Runtime，需要以下两项系统权限：

1. **辅助功能**（`系统设置 → 隐私与安全性 → 辅助功能`）：用于监测打开/保存对话框（含 Powerbox XPC 面板）、在需要时通过辅助功能回退读取访达窗口，以及触发 `Cmd+Shift+G` 路径跳转。
2. **自动化**（`系统设置 → 隐私与安全性 → 自动化`）：用于通过 Apple Events 读取运行中的 Finder、Bloom 和 QSpace 打开的文件夹路径与标签页。

---

## 架构与模块划分

```text
Sources/FOS/
├── Core/        # 共享模型、协议、FuzzyMatcher、FOSSettings、FOSLogger、HelperIPC
├── Dialog/      # 基于 AXUIElement 的打开/保存对话框追踪器与路径跳转控制器
├── Providers/   # Finder、Bloom、QSpace 实时目录提供者与聚合器
├── UI/          # 悬浮快捷跳转栏 NSPanel、菜单栏状态项、偏好设置窗口
└── App/         # 纯 AppKit main.swift、AppDelegate、全局快捷键、Helper 启动器
```

### 坐标系约定

- **辅助功能（`AXPosition`/`AXSize`）与 CoreGraphics（`CGWindowBounds`）**：采用 Quartz 左上角全局坐标系（主屏幕左上角为 `(0, 0)`，`+Y` 向下）。
- **AppKit（`NSWindow.frame`、`NSScreen.frame`）**：采用 Cocoa 左下角全局坐标系（主屏幕左下角为 `(0, 0)`，`+Y` 向上）。
- **`OpenSaveDialogInfo.frame`** 始终使用 **AppKit 全局屏幕坐标系**（可直接用于 `NSWindow.setFrame` 与 `NSScreen.visibleFrame` 边界裁剪）。从 AX/Quartz 坐标转换时请使用 `ScreenCoordinateConverter.axToAppKit(_:)` 或 `OpenSaveDialogInfo.fromAXFrame(...)`。

---

## 本地构建、签名与打包

```bash
# 构建 debug arm64 二进制
swift build --arch arm64

# 运行单元测试（arm64）
swift test --arch arm64

# 构建并签名独立 Release 应用包 -> build/FOS.app
# 自动选择钥匙串中的 "Developer ID Application" 证书，启用 Hardened Runtime 与 Apple 安全时间戳
./scripts/build_app.sh --configuration release

# 构建并签名可分发的 arm64 DMG -> build/FOS-1.1.3-arm64.dmg
# 包含 FOS.app + Applications 替身 + HiDPI 背景（Resources/DMG/background.tiff）
# + 自定义卷图标 + Finder .DS_Store 布局，并对 DMG 签名和校验
./scripts/build_dmg.sh --rebuild

# 构建、签名、提交 Apple 公证并装订票据（默认使用 FOS_NOTARY_PROFILE 或 'Appchivist-notary'，
# 也可通过 --notarize-profile <profile-name> 指定钥匙串配置）
./scripts/build_dmg.sh --rebuild --notarize
./scripts/build_dmg.sh --rebuild --notarize-profile <profile-name>

# 可选：重新生成 Resources/DMG/background.{png,@2x.png,tiff}
swift ./scripts/generate_dmg_background.swift --version 1.1.3

# 可选：本地 ad-hoc 签名构建（无需 Developer ID 证书，不启用 Hardened Runtime）
./scripts/build_app.sh --configuration debug --adhoc
./scripts/build_dmg.sh --rebuild --adhoc
```

### 代码签名说明

- `scripts/build_app.sh` 与 `scripts/build_dmg.sh` 会自动从登录钥匙串选择第一个有效的 **`Developer ID Application`** 证书（`security find-identity -v -p codesigning`）。
- 可通过 `--sign-identity <name-or-sha1>` 或环境变量 `FOS_SIGN_IDENTITY` 覆盖签名身份，或传入 `--adhoc` 显式进行本地 ad-hoc 签名（`-`）。若钥匙串中不存在 `Developer ID Application` 证书且未指定签名身份，脚本会发出警告并回退到 ad-hoc 签名。
- Developer ID 构建会对 `FOS.app` 使用 `--force --deep --options runtime --timestamp --entitlements Resources/FOS.entitlements` 签名，并对最终 `.dmg` 使用 `--force --timestamp` 签名。
- 两个脚本均会执行签名校验（`codesign --verify --deep --strict`），输出 `Authority=`、`TeamIdentifier=` 与 `flags=`，并严格校验二进制仅包含 `arm64` 架构（`lipo -archs`）。

---

## 开源协议

本项目基于 [MIT 协议](LICENSE) 开源。
