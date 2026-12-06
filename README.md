# AuraEQ

macOS 声控 5K 实时着色器桌面壁纸 + 实时频谱均衡器 + 粒子歌词播放器（Tauri v2 + Rust + WebGL2 + CoreAudio Process Tap）。

## 核心特性

- **6 款全分辨率 WebGL2 实时着色器壁纸**：`Nebula`（星云流体）、`Liquid`（液态极光）、`Horizon`（赛博透视地平线）、`Blackhole`（星际黑洞吸积盘）、`Prism`（全息棱镜焦散）、`Tunnel`（超光速跃迁隧道），另支持 `Overlay`（纯透明叠加系统壁纸）与自定义图片/视频壁纸。
- **6 款实时音频可视化特效**：`Bars`（96 段镜面柱）、`Radial`（双环星环）、`Wave`（4 层流体声波）、`Galaxy`（150 颗星系引力粒子连线）、`Mirror`（对称色散脉冲翼）、`Orbit`（3D 全息轨道环），配合鼓点检测冲击波与动态火星粒子。
- **7 款桌面歌词引擎**：`粒子重组`（1500+ 像素粒子磁性重组 + 鼓点爆散）、`声波冲浪`、`流星弹幕`、`逐字弹跳`、`流光景深`、`赛博故障`、`竖排大字`。
- **原生 CoreAudio 系统音频捕获（macOS 14.2+）**：无需虚拟声卡，通过 `src-tauri/swift/auraeq_tap.swift`（CoreAudio Process Tap + Accelerate vDSP FFT）60fps 实时驱动桌面。
- **多显示器自适应 & 开机系统守护**：自动监测显示器热插拔与 DPI 变化，支持注册 macOS `LaunchAgent` 静默开机自启与异常守护。
- **菜单栏音乐控制中心**：集成 QQ 音乐 API 搜索、歌单/我喜欢同步（扫码登录自动提取 Cookie）、分页加载与循环/随机/单曲播放控制。

## 本地开发与构建

```bash
# 1. 安装前端依赖
npm install

# 2. 编译 macOS 原生系统音频捕获助手
mkdir -p src-tauri/bin
swiftc -O -framework CoreAudio -framework Accelerate -framework AppKit -framework ApplicationServices \
  src-tauri/swift/auraeq_tap.swift -o src-tauri/bin/auraeq-tap

# 3. 打包 macOS .app
npm run tauri build -- --bundles app
```
