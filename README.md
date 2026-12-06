# AuraEQ

声控 5K 实时着色器桌面壁纸 + 实时频谱均衡器 + 粒子歌词播放器。

## 目录结构

- **`mac/`** — **纯 macOS 原生版（Swift + AppKit `NSPopover` + Metal + CoreAudio Process Tap + Accelerate vDSP + SwiftUI）**
  - 单进程零 WebKit 依赖：可执行文件仅 **1.3 MB**，多屏常驻内存约 **50 MB**
  - 原生 `NSPopover(behavior: .transient)`：全屏应用内点击菜单栏 **100% 零切屏**，点外部空白自动收起
  - 6 款 Metal 5K 实时着色器 + 6 款音频频谱 + 7 款动态/粒子歌词引擎 + QQ 音乐 API 歌单/分页/扫码登录自动抓 Cookie + `LaunchAgent` 开机守护
- **`windows/`** — Windows 原生版目录（规划：Win32 `WorkerW` + Direct3D + WASAPI Loopback）
- **`src/` & `src-tauri/`** — 早期 Tauri v2 跨平台原型归档

## 编译与安装 macOS 原生版

```bash
cd mac
./build_app.sh
cp -R dist/AuraEQ.app /Applications/AuraEQ.app
open /Applications/AuraEQ.app
```
