import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var store = ConfigStore.shared
    @ObservedObject var audio = AudioTapEngine.shared

    @State private var selectedTab: Int = 0

    let onClose: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            // Top bar
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    tabPill("音乐", tag: 0)
                    tabPill("视觉", tag: 1)
                }
                .padding(2)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))

                Spacer()

                Toggle("", isOn: $store.config.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Color(red: 0.19, green: 0.82, blue: 0.35))
                    .labelsHidden()
                    .help("开启/关闭桌面动态壁纸")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }

            // Keep both tabs mounted in ZStack so switching tabs is instantaneous (0ms, zero view rebuild hitch)
            ZStack {
                MusicTabView(onClose: onClose)
                    .opacity(selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 0)
                VisualTabView()
                    .opacity(selectedTab == 1 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(Color.white.opacity(0.1))

            HStack {
                Text(audio.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
                Spacer()
                Button("退出 AuraEQ", action: onQuit)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
            }
        }
        .padding(14)
        .frame(width: 368, height: 590)
        .background(Color.clear)
        .preferredColorScheme(.dark)
    }

    private func tabPill(_ title: String, tag: Int) -> some View {
        let active = selectedTab == tag
        return Button {
            selectedTab = tag
        } label: {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.55))
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
                .background(active ? Color.white.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

/// Horizontal chip strip supporting mouse click-drag, mouse wheel, AND trackpad two-finger swipe,
/// while preserving instant taps on buttons inside.
private struct DraggableHorizontalBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @State private var offsetX: CGFloat = 0
    @State private var dragStartOffset: CGFloat? = nil
    @State private var containerW: CGFloat = 0
    @State private var contentW: CGFloat = 0

    private var minOffset: CGFloat {
        min(0, containerW - contentW)
    }

    var body: some View {
        GeometryReader { geo in
            content()
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { inner in
                        Color.clear
                            .onAppear { contentW = inner.size.width }
                            .onChange(of: inner.size.width) { _, newW in
                                contentW = newW
                                offsetX = max(min(0, containerW - newW), min(0, offsetX))
                            }
                    }
                )
                .offset(x: offsetX)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onAppear { containerW = geo.size.width }
                .onChange(of: geo.size.width) { _, newW in
                    containerW = newW
                    offsetX = max(min(0, newW - contentW), min(0, offsetX))
                }
        }
        .frame(height: 28)
        .clipped()
        .contentShape(Rectangle())
        .background(
            ScrollWheelCatcher { dx, dy in
                let delta = abs(dx) > abs(dy) ? dx : dy
                guard delta != 0 else { return }
                offsetX = max(minOffset, min(0, offsetX + delta))
            }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 6)
                .onChanged { val in
                    let base = dragStartOffset ?? offsetX
                    if dragStartOffset == nil { dragStartOffset = offsetX }
                    offsetX = max(minOffset, min(0, base + val.translation.width))
                }
                .onEnded { _ in
                    dragStartOffset = nil
                }
        )
    }
}

private struct ScrollWheelCatcher: NSViewRepresentable {
    let onScroll: (CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> WheelView {
        let v = WheelView()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ nsView: WheelView, context: Context) {
        nsView.onScroll = onScroll
    }

    final class WheelView: NSView {
        var onScroll: ((CGFloat, CGFloat) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self = self, let win = self.window, event.window === win else { return event }
                let pt = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(pt) else { return event }
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
                self.onScroll?(event.scrollingDeltaX * scale, event.scrollingDeltaY * scale)
                return nil
            }
        }

        deinit {
            if let m = monitor { NSEvent.removeMonitor(m) }
        }
    }
}

// MARK: - Music Tab (Isolated so visual tab never re-renders on playback clock ticks)
private struct MusicTabView: View {
    @ObservedObject var music = QQMusicService.shared
    @State private var searchText: String = ""
    @State private var isDraggingSeek: Bool = false
    @State private var dragSeekRatio: Double = 0
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                    TextField("搜索歌曲或歌手", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                        .onSubmit {
                            Task { await music.search(searchText) }
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.09), lineWidth: 0.5))

                Button(music.isLoggedIn ? "切换" : "登录") {
                    onClose()
                    music.openLoginWindow(clearExisting: true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))

                if music.isLoggedIn {
                    Button("登出") { music.logout() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.68))
                        .padding(.horizontal, 9)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    Task { await music.loadPlaylists() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 28, height: 30)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("刷新歌单")
            }

            HStack {
                Text(music.isLoggedIn ? "已登录 QQ 音乐 · \(music.userUin)" : "未登录 · 扫码同步个人歌单与 VIP")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.44))
                Spacer()
            }

            // Playlist chips (supports mouse click-drag, mouse wheel, and trackpad swipe)
            DraggableHorizontalBar {
                HStack(spacing: 5) {
                    Button {
                        music.selectHistoryView()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 10))
                            Text("最近播放")
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: music.isViewingHistory ? .semibold : .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        music.isViewingHistory ? Color.white.opacity(0.92) : Color.white.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .foregroundStyle(music.isViewingHistory ? Color(white: 0.08) : .white.opacity(0.75))

                    ForEach(music.playlists) { pl in
                        let active = !music.isViewingHistory && pl.id == music.activePlaylistId
                        Button(pl.name) {
                            Task { await music.selectPlaylist(pl) }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            active ? Color.white.opacity(0.92) : Color.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                        .foregroundStyle(active ? Color(white: 0.08) : .white.opacity(0.75))
                    }
                }
            }

            HStack {
                Text(music.listTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.48))
                Spacer()
                if music.isViewingHistory && !music.history.isEmpty {
                    Button("清空") {
                        music.clearHistory()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.trailing, 4)
                }
                if !music.queue.isEmpty {
                    Text(music.totalSongs > music.queue.count ? "\(music.queue.count) / \(music.totalSongs) 首" : "\(music.queue.count) 首")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.38))
                }
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    if music.queue.isEmpty {
                        Text(music.isLoadingList ? "正在加载…" : (music.isViewingHistory ? "暂无播放记录" : "选择歌单或搜索歌曲"))
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.38))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                    } else {
                        ForEach(Array(music.queue.enumerated()), id: \.offset) { idx, song in
                            let isCurr = music.currentSong?.mid == song.mid
                            let savedProg = music.isViewingHistory ? music.savedProgress(for: song.mid) : nil
                            let liked = music.isLiked(song)
                            HStack(spacing: 4) {
                                Button {
                                    Task { await music.playIndex(idx) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(isCurr ? "▶" : String(format: "%02d", idx + 1))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(isCurr ? Color(red: 0.19, green: 0.82, blue: 0.35) : .white.opacity(0.35))
                                            .frame(width: 18)
                                        Text(song.name)
                                            .font(.system(size: 12, weight: isCurr ? .semibold : .regular))
                                            .foregroundStyle(isCurr ? .white : .white.opacity(0.88))
                                            .lineLimit(1)
                                        Spacer()
                                        if let prog = savedProg, prog.position > 5, (prog.duration <= 0 || prog.position < prog.duration - 8) {
                                            Text(fmtTime(prog.position))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(Color(red: 0.37, green: 0.85, blue: 0.96).opacity(0.8))
                                        }
                                        Text(song.singer)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.white.opacity(0.44))
                                            .lineLimit(1)
                                            .frame(maxWidth: 76, alignment: .trailing)
                                    }
                                    .padding(.leading, 10)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Task { await music.toggleLike(song) }
                                } label: {
                                    Image(systemName: liked ? "heart.fill" : "heart")
                                        .font(.system(size: 11))
                                        .foregroundStyle(liked ? Color(red: 1.0, green: 0.31, blue: 0.43) : .white.opacity(0.28))
                                        .frame(width: 26, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.trailing, 4)
                                .help(liked ? "取消喜欢" : "添加到我喜欢")
                            }
                            .background(isCurr ? Color.white.opacity(0.11) : .clear)
                            Divider().overlay(Color.white.opacity(0.05))
                        }

                        if music.hasMore {
                            Button {
                                Task { await music.loadMore() }
                            } label: {
                                Text(music.isLoadingList ? "加载中…" : "加载更多 (\(music.queue.count)/\(music.totalSongs))")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.07), lineWidth: 0.5))

            if !music.notice.isEmpty {
                Text(music.notice)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.5))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            // Apple Music style Playback Deck
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(music.currentSong.map { "\($0.name) - \($0.singer)" } ?? "未在播放")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let curr = music.currentSong {
                        let liked = music.isLiked(curr)
                        Button {
                            Task { await music.toggleLike(curr) }
                        } label: {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: 11.5))
                                .foregroundStyle(liked ? Color(red: 1.0, green: 0.31, blue: 0.43) : .white.opacity(0.55))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(liked ? "取消喜欢" : "添加到我喜欢")
                    }
                    Spacer()
                    let displayTime = isDraggingSeek ? (dragSeekRatio * music.duration) : music.currentTime
                    Text("\(fmtTime(displayTime)) / \(fmtTime(music.duration))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.45))
                }

                GeometryReader { geo in
                    let livePct = music.duration > 0 ? min(1, max(0, music.currentTime / music.duration)) : 0
                    let pct = isDraggingSeek ? dragSeekRatio : livePct
                    let trackW = max(1, geo.size.width)
                    let thumbSize: CGFloat = isDraggingSeek ? 11 : 8
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.16))
                            .frame(height: isDraggingSeek ? 4.5 : 3.5)
                        Capsule()
                            .fill(Color.white)
                            .frame(width: trackW * pct, height: isDraggingSeek ? 4.5 : 3.5)
                        Circle()
                            .fill(Color.white)
                            .frame(width: thumbSize, height: thumbSize)
                            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                            .offset(x: max(0, min(trackW - thumbSize, trackW * pct - thumbSize * 0.5)))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard music.duration > 0 else { return }
                                isDraggingSeek = true
                                dragSeekRatio = min(1, max(0, Double(value.location.x / trackW)))
                            }
                            .onEnded { value in
                                guard music.duration > 0 else {
                                    isDraggingSeek = false
                                    return
                                }
                                let finalRatio = min(1, max(0, Double(value.location.x / trackW)))
                                music.seek(to: finalRatio)
                                isDraggingSeek = false
                            }
                    )
                }
                .frame(height: 16)

                HStack(spacing: 8) {
                    Button {
                        music.playMode = music.playMode.next
                    } label: {
                        Image(systemName: music.playMode.iconName)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help(music.playMode.tooltip)

                    Spacer()

                    HStack(spacing: 12) {
                        Button { music.playPrev() } label: {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)

                        Button { music.togglePlayPause() } label: {
                            Image(systemName: music.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(white: 0.08))
                                .frame(width: 30, height: 30)
                                .background(Color.white, in: Circle())
                        }
                        .buttonStyle(.plain)

                        Button { music.playNext() } label: {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    HStack(spacing: 5) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.55))
                        Slider(value: $music.volume, in: 0...1)
                            .controlSize(.mini)
                            .tint(.white)
                            .frame(width: 58)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.09), lineWidth: 0.5))
        }
    }

    private func fmtTime(_ sec: Double) -> String {
        guard sec.isFinite && sec >= 0 else { return "00:00" }
        let s = Int(sec)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - Visuals Tab (Isolated from QQMusicService clock ticks)
private struct VisualTabView: View {
    @ObservedObject var store = ConfigStore.shared
    @State private var autostartEnabled: Bool = LaunchAgentManager.isEnabled()
    @State private var surpriseIdx: Int = 0

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 9) {
                groupCard(title: "频谱样式", trailing: AnyView(
                    Button("随机搭配") { applySurprise() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                )) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 4), spacing: 5) {
                        ForEach(VisualizerStyle.allCases) { style in
                            selectChip(style.label, active: store.config.style == style) {
                                store.config.style = style
                            }
                        }
                    }
                }

                // 5K Metal Shaders with visual gradient thumbnails!
                groupCard(title: "背景着色器") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 4), spacing: 5) {
                        ForEach(WallpaperPreset.allCases) { preset in
                            shaderThumbCell(preset)
                        }
                    }
                }

                // Palette Dots & Lyric Engines
                groupCard(title: "配色与歌词", trailing: AnyView(
                    Toggle("显示歌词", isOn: $store.config.showLyrics)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                )) {
                    if store.config.wallpaperPreset == .hexDesk {
                        HStack(spacing: 5) {
                            selectChip("深色系", active: !store.config.hexLightMode, compact: true) {
                                store.config.hexLightMode = false
                            }
                            selectChip("浅色系", active: store.config.hexLightMode, compact: true) {
                                store.config.hexLightMode = true
                            }
                        }
                    }
                    HStack(spacing: 5) {
                        ForEach(ColorTheme.allCases) { theme in
                            paletteDotChip(theme)
                        }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 4), spacing: 5) {
                        ForEach(LyricStyle.allCases) { ls in
                            selectChip(ls.label, active: store.config.lyricStyle == ls, compact: true) {
                                store.config.lyricStyle = ls
                            }
                        }
                    }
                }

                // Hairline Sliders (-1.0 ... 1.0, 0 = effect default; remembered per wallpaperPreset)
                groupCard(title: "参数微调", trailing: AnyView(
                    Button("重置") {
                        store.config.setAdjustment(PresetAdjustments(), for: store.config.wallpaperPreset)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                )) {
                    sliderRow("透明度", value: adjBinding(\.opacity), range: -1.0...1.0, text: formatOffset(adjValue(\.opacity)))
                    sliderRow("灵敏度", value: adjBinding(\.sensitivity), range: -1.0...1.0, text: formatOffset(adjValue(\.sensitivity)))
                    sliderRow("低音发光", value: adjBinding(\.bassGlow), range: -1.0...1.0, text: formatOffset(adjValue(\.bassGlow)))
                }

                HStack {
                    Toggle("开机自启与异常守护", isOn: $autostartEnabled)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                        .onChange(of: autostartEnabled) { _, newVal in
                            autostartEnabled = LaunchAgentManager.setEnabled(newVal)
                        }
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func shaderThumbCell(_ preset: WallpaperPreset) -> some View {
        let active = store.config.wallpaperPreset == preset
        return Button {
            store.config.wallpaperPreset = preset
        } label: {
            VStack(spacing: 4) {
                shaderPreviewGradient(preset)
                    .frame(height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                Text(preset.label)
                    .font(.system(size: 10, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? .white : .white.opacity(0.68))
            }
            .padding(4)
            .background(active ? Color.white.opacity(0.13) : Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(active ? Color.white.opacity(0.85) : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func shaderPreviewGradient(_ preset: WallpaperPreset) -> some View {
        switch preset {
        case .alpine:
            RadialGradient(colors: [Color(red: 0.21, green: 0.94, blue: 1), Color(red: 0.36, green: 0.13, blue: 0.71), Color(red: 0.03, green: 0.04, blue: 0.1)], center: .topLeading, startRadius: 2, endRadius: 48)
        case .amber:
            LinearGradient(colors: [Color(red: 0.04, green: 0.06, blue: 0.15), Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.66, green: 0.33, blue: 0.97), Color(red: 0.96, green: 0.25, blue: 0.37)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .aurora:
            LinearGradient(colors: [Color(red: 0.11, green: 0.06, blue: 0.23), Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.05, green: 0.02, blue: 0.11), Color(red: 0.66, green: 0.33, blue: 0.97)], startPoint: .top, endPoint: .bottom)
        case .blackhole:
            RadialGradient(colors: [.black, Color(red: 1, green: 0.55, blue: 0.22), Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.02, green: 0.03, blue: 0.07)], center: .center, startRadius: 3, endRadius: 26)
        case .prism:
            AngularGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.14), Color(red: 0.96, green: 0.45, blue: 0.71), Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.65, green: 0.55, blue: 0.98), Color(red: 0.05, green: 0.06, blue: 0.14)], center: .center)
        case .tunnel:
            RadialGradient(colors: [.white, Color(red: 0.13, green: 0.96, blue: 0.9), Color(red: 0.49, green: 0.13, blue: 0.8), Color(red: 0.04, green: 0.05, blue: 0.12)], center: .center, startRadius: 1, endRadius: 30)
        case .meshTunnel:
            RadialGradient(colors: [.black, Color(red: 0.08, green: 0.92, blue: 1.0), Color(red: 0.12, green: 0.34, blue: 0.92), Color(red: 0.01, green: 0.02, blue: 0.06)], center: .center, startRadius: 3, endRadius: 28)
        case .bokeh:
            RadialGradient(colors: [Color(red: 0.12, green: 0.88, blue: 0.62), Color(red: 0.03, green: 0.42, blue: 0.56), Color(red: 0.01, green: 0.03, blue: 0.03)], center: .center, startRadius: 2, endRadius: 32)
        case .hexDesk:
            LinearGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.11), Color(red: 0.16, green: 0.48, blue: 0.62), Color(red: 0.04, green: 0.06, blue: 0.09)], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .transparent:
            LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private func paletteDotChip(_ theme: ColorTheme) -> some View {
        let active = store.config.colorTheme == theme
        let dotColor: Color = {
            switch theme {
            case .auto: return Color(red: 0.66, green: 0.55, blue: 0.98)
            case .cyber: return Color(red: 0.21, green: 0.94, blue: 1)
            case .sunset: return Color(red: 1.0, green: 0.55, blue: 0.33)
            case .emerald: return Color(red: 0.19, green: 0.82, blue: 0.35)
            case .ice: return Color(red: 0.86, green: 0.92, blue: 1)
            }
        }()
        return Button {
            store.config.colorTheme = theme
        } label: {
            HStack(spacing: 4) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(theme.label).font(.system(size: 10.5))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .foregroundStyle(active ? .white : .white.opacity(0.72))
            .background(active ? Color.white.opacity(0.14) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(active ? Color.white.opacity(0.7) : .clear, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func groupCard<Content: View>(title: String, trailing: AnyView? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.62))
                Spacer()
                if let trailing { trailing }
            }
            content()
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
    }

    private func selectChip(_ title: String, active: Bool, compact: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 10.5 : 11.5, weight: active ? .semibold : .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, compact ? 6 : 7)
                .background(active ? Color.white.opacity(0.92) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(active ? Color(white: 0.08) : .white.opacity(0.78))
        }
        .buttonStyle(.plain)
    }

    private func adjValue(_ keyPath: WritableKeyPath<PresetAdjustments, Double>) -> Double {
        store.config.adjustments(for: store.config.wallpaperPreset)[keyPath: keyPath]
    }

    private func adjBinding(_ keyPath: WritableKeyPath<PresetAdjustments, Double>) -> Binding<Double> {
        Binding(
            get: {
                store.config.adjustments(for: store.config.wallpaperPreset)[keyPath: keyPath]
            },
            set: { newValue in
                let preset = store.config.wallpaperPreset
                var adj = store.config.adjustments(for: preset)
                adj[keyPath: keyPath] = newValue
                store.config.setAdjustment(adj, for: preset)
            }
        )
    }

    private func formatOffset(_ v: Double) -> String {
        if abs(v) < 0.005 { return "0.00" }
        return String(format: "%+.2f", v)
    }

    private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, text: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 48, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.mini)
                .tint(.white)
            Text(text)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 36, alignment: .trailing)
        }
    }

    private func applySurprise() {
        let combos: [(WallpaperPreset, VisualizerStyle, ColorTheme, LyricStyle)] = [
            (.blackhole, .subwoofer, .emerald, .neon),
            (.aurora, .bars, .cyber, .cinema),
            (.alpine, .subwoofer, .cyber, .particle),
            (.meshTunnel, .bars, .cyber, .particle),
            (.prism, .bars, .ice, .wavetext),
            (.alpine, .radial, .emerald, .particle),
        ]
        let c = combos[surpriseIdx % combos.count]
        surpriseIdx += 1
        store.config.wallpaperPreset = c.0
        store.config.style = c.1
        store.config.colorTheme = c.2
        store.config.lyricStyle = c.3
    }
}
