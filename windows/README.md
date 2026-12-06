# AuraEQ — Windows Native (Planned)

Windows 原生版本目录（规划架构）：
- **桌面壁纸层挂载**：Win32 `Progman` (`0x052C`) → `WorkerW` 挂载在桌面图标层下方
- **GPU 着色器渲染**：Direct3D 11 / HLSL + Direct2D
- **系统音频采集**：WASAPI Loopback + FFT
- **系统托盘与面板**：WinUI 3 / Native Tray Popover
