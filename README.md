# 明暗壁纸 · AutoWallpaper

一款 macOS 原生小工具：跟随系统浅色／深色外观，自动切换桌面背景。背景可选本地图片，也可选纯色（内含莫兰迪色板）。全程本地运行，不联网、不采集数据。

## 功能

- **随外观自动切换**：系统切到浅色用「昼」背景，切到深色用「夜」背景，覆盖全部显示器。
- **两种背景来源**：浅色与深色各自独立，可一边用图片、另一边用纯色。
- **图片**：系统文件面板选取或直接拖入，支持预览、恢复默认、两侧对调。
- **纯色**：莫兰迪 8 色、常用 8 色，另有自定义取色器任意选色。
- **菜单栏操作**：状态项显示「昼／夜」，点开即可选背景、立即应用、退出。
- **可退出**：提供「退出（本次）」与「退出并停用开机自启」两级选项。
- **可恢复**：安装前记录原壁纸，卸载时完整还原。

## 安装

**方式一：DMG（推荐）**

打开 `AutoWallpaper-1.0.dmg`，把 `AutoWallpaper.app` 拖入 `Applications` 文件夹。首次运行若被系统拦截，在「系统设置 → 隐私与安全性」中允许。

**方式二：源码编译**

需 macOS 与 Xcode 命令行工具（`xcode-select --install`）。在项目目录双击 `install.command`，它会自动编译、写入默认壁纸、注册开机自启。

编译命令（等价于安装脚本第一步）：

```bash
swiftc -O -swift-version 5 -parse-as-library \
  -o bin/AutoWallpaper src/AutoWallpaper.swift \
  -framework AppKit -framework Foundation \
  -framework ImageIO -framework UniformTypeIdentifiers
```

## 使用

- 双击 `AutoWallpaper.app` 打开选背景窗口；或点菜单栏「昼／夜」→「选择背景…」（⌘,）。
- 分别为浅色、深色指定图片或纯色，点「保存并应用」即时生效。
- 命令行入口：`bin/AutoWallpaper status` 查看状态，`log` 查日志。

| 命令 | 作用 |
| --- | --- |
| `status` | 查看当前外观、配置与桌面壁纸 |
| `picker` | 打开图形化选背景窗口 |
| `setup <浅色图> <深色图>` | 指定两张壁纸并立即应用 |
| `color <浅色值\|-> <深色值\|->` | 指定两种外观的纯色背景，`-` 表示回退为图片 |
| `once` / `verify` | 立即应用一次 / 自检壁纸接口 |
| `snapshot` / `restore` | 记录 / 恢复安装前的原壁纸 |
| `quit` / `quit-disable` | 退出运行 / 退出并停用开机自启 |

## 卸载

双击 `uninstall.command`：停止后台进程、移走启动项配置（留档不删）、恢复安装前的桌面壁纸。

## 文件说明

| 文件 | 用途 |
| --- | --- |
| `src/AutoWallpaper.swift` | 全部源码，原生 Swift / AppKit |
| `AutoWallpaper-1.0.dmg` | 安装包 |
| `install.command` / `uninstall.command` | 一键安装 / 卸载脚本 |
| `tools/make_wallpapers.py` | 生成默认壁纸（宣纸米白昼、墨蓝夜） |
| `wallpapers/` | 两张默认壁纸 |
| `AppIcon.icns` | 应用图标（阴阳式昼夜圆） |

## 数据存储

配置与生成的纯色壁纸：`~/Library/Application Support/AutoWallpaper/`
运行日志：`~/Library/Logs/AutoWallpaper.log`
开机自启：`~/Library/LaunchAgents/cn.ntvu.autowallpaper.plist`

所有数据均在本机，删除应用不影响系统其它设置。
