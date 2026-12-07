<div align="center">

# AuraEQ

**纯原生 macOS 5K 实时着色器桌面壁纸 · 声控频谱均衡器 · 粒子歌词播放器**

<sub>Swift + Metal + AppKit (`NSPopover`) + CoreAudio Process Tap + Accelerate vDSP · 单进程仅 **1.3 MB** · 常驻内存 **~50 MB** · 全屏应用 **0 切屏**</sub>

<p>
  <img src="https://img.shields.io/badge/Platform-macOS%2014.2%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.2+" />
  <img src="https://img.shields.io/badge/GPU-Metal%205K%20Shaders-6366f1?style=flat-square" alt="Metal Shaders" />
  <img src="https://img.shields.io/badge/Binary-1.3%20MB-22c55e?style=flat-square" alt="1.3 MB" />
  <img src="https://img.shields.io/badge/RAM-~50%20MB-38bdf8?style=flat-square" alt="50 MB RAM" />
  <img src="https://img.shields.io/badge/Audio-CoreAudio%20Process%20Tap-f59e0b?style=flat-square" alt="CoreAudio Tap" />
</p>

</div>

---

## 🎬 实机效果演示

> **直接渲染在桌面壁纸层（桌面图标下方、完全鼠标穿透），任意软件播放声音自动响应，静音自动平滑淡出，绝不打扰正常办公与全屏游戏。**

<div align="center">
  <img src="./docs/demo.gif" alt="AuraEQ 实机效果演示" width="820" />
  <br />
  <sub>
    原生 Metal 60fps 实机录制：星云镜面柱 + 1350 像素粒子重组歌词 → 星际黑洞 + 3D 全息轨道环 → 超光速隧道 + 星系连线 & 声波冲浪字 ·
    <a href="./docs/demo.mp4">观看 720P 30fps 原片 (MP4)</a>
  </sub>
</div>

<br />

### ✨ 多场景视觉矩阵（7 着色器 × 11 频谱 × 7 歌词引擎 × 5 配色 = 2,695+ 种组合）

<table>
  <tr>
    <td align="center" width="33.3%">
      <img src="./docs/preview-nebula.jpg" alt="Nebula + Bars + Particle Lyrics" />
      <br />
      <strong>星云流体 × 96 段镜面柱 × 粒子重组歌词</strong>
      <br />
      <sub>1350+ 发光粒子磁性重组成字，鼓点爆发冲击波与水面镜像倒影</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="./docs/preview-blackhole.jpg" alt="Blackhole + Orbit + Neon Lyrics" />
      <br />
      <strong>星际黑洞 × 3D 全息轨道 × 色散故障字</strong>
      <br />
      <sub>旋转引力吸积盘随重低音耀斑脉冲，3 层陀螺仪光环分频震动</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="./docs/preview-tunnel.jpg" alt="Tunnel + Galaxy + WaveText" />
      <br />
      <strong>超光速隧道 × 星系粒子场 × 声波冲浪字</strong>
      <br />
      <sub>140 颗星系节点动态拉出引力连线，每个汉字骑在实时 FFT 声波上冲浪</sub>
    </td>
  </tr>
</table>

---

## 🎨 视觉与创意效果一览

### 1. 7 款原生 Metal 5K 实时着色器壁纸（零模糊、全 Retina 数学解析级渲染）
| 着色器 | 视觉风格与声控响应 |
| :--- | :--- |
| **`Nebula`（星云）** | Domain-warped 流体宇宙星云 + 闪烁星海 + 中心低音能量核 |
| **`Liquid`（极光）** | Apple Vision Pro 风格 5 层 3D 彩虹流动液态丝绸光带 |
| **`Horizon`（地平线）** | 3D 透视推进赛博发光网格 + 体积霞光天空 + 激光地平线 |
| **`Blackhole`（黑洞）** | 《星际穿越》风旋转引力吸积盘 + 蓝移光环 + 重低音耀斑脉冲 |
| **`Prism`（棱镜）** | 全息 3D 光学彩虹折射焦散，随中高频流转变色 |
| **`Tunnel`（隧道）** | 极坐标 3D 霓虹能量虫洞，随重低音实时加速跃迁 |
| **`MeshTunnel`（网格虫洞）** | 3D 透视三角线框洞穴虫洞，无限穿行的电光青蓝网格隧道与中心黑洞深渊 |
| **`Overlay`（透明）** | 纯透明背景，直接将频谱、粒子与歌词叠加在你自己的 macOS 系统壁纸上 |

### 2. 11 款实时音频可视化特效（内置鼓点检测器 + 扩散冲击波 + 火星粒子）
- **`Bars`（镜面柱状）**：96 段高密度渐变圆角柱 + 物理弹性峰值悬浮点 + 激光中轴 + 镜像倒影。
- **`Radial`（双环星环）**：96 射线内外双环 360° 旋转星环 + 能量核心环。
- **`Wave`（流体声波）**：4 层高光霓虹丝带叠加波动。
- **`Galaxy`（星系粒子）**：140 颗 3D 椭圆轨道星体，邻近节点动态连成发光星云丝线。
- **`Terrain`（声波山脉）**：28 层 3D 透视推进声波山脊（Joy Division × 赛博峡谷），实时看见过去旋律向远方推进与前后遮挡。
- **`Ferrofluid`（磁流体）**：物理磁流体液态金属核，多阶谐波拉出弹性尖刺，重低音击飞液滴并由磁力弹簧拉回。
- **`Arc`（高压电弧）**：左右双特斯拉电极间 4 层分形高压闪电 + 随机分叉电弧，白炽电芯随频谱与鼓点炸裂。
- **`Cymatics`（声学共振）**：真实克拉尼驻波共振图，7 层干涉节点曲线与 288 颗共振光粒随低中高频动态坍缩重组。
- **`FlowField`（流体场线）**：240 条纤细发光拖尾沿实时扭曲的矢量流场游走，低音瞬间卷起流体漩涡。
- **`Curtain`（流光丝幕）**：3 层向磁天顶汇聚的 3D 折叠体积流光丝绸，随实时频谱翻涌舞动。
- **`Vortex`（回声光环）**：22 层 3D 纵深声波光环从画面深处持续涌向眼前，将过去旋律的波形在空间中逐层放大消散。

### 3. 7 款创意歌词引擎
- **`✨ 粒子重组`（Particle）**：实时采样中英文字形像素生成 **1350+ 颗发光粒子**，换句时通过 2D 弹簧物理从上一句磁性重组为下一句，鼓点爆发时触发粒子震散冲击波。
- **`🌊 声波冲浪`（WaveText）**：歌词逐字骑在实时 FFT 频谱波峰上起伏摇摆。
- **`☄️ 流星弹幕`（Meteor）**：每句新歌词化作流星划入屏幕中央并迸发星屑火花。
- **`逐字弹跳` / `流光景深` / `色散故障` / `竖排大字`**：覆盖电影感、赛博朋克与东方竖排美学。

---

## ⚡ 为什么体验如此丝滑（纯原生 macOS 架构）

- **零虚拟声卡直连系统音频**：基于 macOS 14.2+ 原生 **CoreAudio Process Tap** + **Accelerate vDSP** 硬件加速 FFT，同进程内存零拷贝直传 Metal GPU，无需安装 BlackHole 等虚拟驱动。
- **100% 不影响正常使用**：
  - 壁纸挂载在 `kCGDesktopWindowLevel + 1`（桌面图标下方、完全鼠标穿透）；
  - 顶部菜单栏使用原生 **`NSStatusItem` + `NSPopover(behavior: .transient)`**，在任何全屏应用里点开**绝不切回桌面**，点空白处自动收起；
  - `LSUIElement = true` 不占 Dock 栏、不出现在 `Cmd + Tab` 中。
- **多显示器热插拔自动居中**：监听原生 `didChangeScreenParametersNotification`，插拔外接屏或切换 Retina / 非 Retina 显示器瞬间自动贴合居中。
- **内置轻量音乐中心 & 开机系统守护**：菜单栏集成 QQ 音乐 API（扫码登录自动抓 Cookie、我的歌单/我喜欢、50 首分页加载、搜索、列表循环/随机/单曲循环、精确 LRC 同步）与 `launchd` LaunchAgent 静默开机自启。

---

## 📁 仓库结构

```text
AuraEQ/
├── mac/                         # 纯 macOS 原生工程（Swift + Metal + AppKit + SwiftUI）
│   ├── Package.swift
│   ├── build_app.sh             # 一键编译打包 mac/dist/AuraEQ.app
│   └── Sources/AuraEQ/
│       ├── AuraEQApp.swift      # 菜单栏 NSStatusItem + NSPopover 入口
│       ├── MetalWallpaperView.swift    # 6 款原生 Metal 5K 着色器
│       ├── VisualizerOverlayView.swift # 6 款频谱 + 7 款动态/粒子歌词引擎
│       ├── AudioTapEngine.swift        # 同进程 CoreAudio Tap + vDSP FFT
│       ├── DesktopWallpaperManager.swift # 多屏桌面层窗口与热插拔管理
│       ├── QQMusicService.swift        # 异步 URLSession QQ 音乐 API + AVPlayer + LRC
│       ├── MenuBarPopoverView.swift    # 原生 SwiftUI 双 Tab 控制中心
│       └── Config.swift                # 配置持久化与 LaunchAgent 守护
├── windows/                     # Windows 原生版目录（规划：WorkerW + Direct3D + WASAPI）
├── docs/                        # 实机录屏动图（demo.gif / demo.mp4）与高清效果截图
└── src/ & src-tauri/            # 早期 Tauri v2 原型归档
```

---

## 🚀 快速编译与运行（macOS 14.2+）

```bash
git clone https://github.com/wei120698598-dot/AuraEQ.git
cd AuraEQ/mac

# 一键编译打包原生 AuraEQ.app（约 7 秒）
./build_app.sh

# 安装到应用程序并启动
cp -R dist/AuraEQ.app /Applications/AuraEQ.app
open /Applications/AuraEQ.app
```

> 首次运行时，请在「系统设置 → 隐私与安全性 → **录屏与系统录音**」中允许 `AuraEQ`，即可开启全局系统音频频谱响应；在菜单栏「视觉」Tab 中可一键开启 **开机自启与异常守护**。
