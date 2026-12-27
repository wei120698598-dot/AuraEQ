import Foundation
import AVFoundation
import AppKit
import CoreAudio
import MediaPlayer
import WebKit

struct QqSong: Identifiable, Equatable, Codable {
    let mid: String
    let name: String
    let singer: String
    var songId: Int
    var songType: Int
    var id: String { mid }

    init(mid: String, name: String, singer: String, songId: Int = 0, songType: Int = 0) {
        self.mid = mid
        self.name = name
        self.singer = singer
        self.songId = songId
        self.songType = songType
    }

    enum CodingKeys: String, CodingKey {
        case mid, name, singer, songId, songType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mid = try c.decode(String.self, forKey: .mid)
        self.name = try c.decode(String.self, forKey: .name)
        self.singer = try c.decode(String.self, forKey: .singer)
        self.songId = try c.decodeIfPresent(Int.self, forKey: .songId) ?? 0
        self.songType = try c.decodeIfPresent(Int.self, forKey: .songType) ?? 0
    }
}

struct PlayHistoryEntry: Identifiable, Equatable, Codable {
    let song: QqSong
    var lastPosition: Double
    var duration: Double
    var playedAt: TimeInterval
    var id: String { song.mid }
}

struct PlaybackPersistence: Codable {
    var history: [PlayHistoryEntry] = []
    var lastSong: QqSong? = nil
    var lastPosition: Double = 0
    var lastDuration: Double = 0
    var lastPlaylistId: String = ""
    var volume: Float = 0.8
    var playMode: PlayMode = .list
}

struct QqPlaylist: Identifiable, Equatable {
    let id: String
    let name: String
    let count: Int
}

struct LrcLine {
    let time: Double
    let text: String
}

enum PlayMode: String, Codable {
    case list, shuffle, single
    var next: PlayMode {
        switch self {
        case .list: return .shuffle
        case .shuffle: return .single
        case .single: return .list
        }
    }
    var iconName: String {
        switch self {
        case .list: return "repeat"
        case .shuffle: return "shuffle"
        case .single: return "repeat.1"
        }
    }
    var tooltip: String {
        switch self {
        case .list: return "列表循环"
        case .shuffle: return "随机播放"
        case .single: return "单曲循环"
        }
    }
}

@MainActor
final class QQMusicService: ObservableObject {
    static let shared = QQMusicService()

    @Published var playlists: [QqPlaylist] = []
    @Published var activePlaylistId: String = ""
    @Published var listTitle: String = "歌单"
    @Published var queue: [QqSong] = []
    @Published var totalSongs: Int = 0
    @Published var hasMore: Bool = false
    @Published var isLoadingList: Bool = false

    @Published var currentIndex: Int = -1
    @Published var activeSong: QqSong? = nil
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Float = 0.8 {
        didSet {
            player.volume = volume
            savePlaybackState()
        }
    }
    @Published var playMode: PlayMode = .list {
        didSet { savePlaybackState() }
    }
    @Published var notice: String = ""
    @Published var history: [PlayHistoryEntry] = []
    @Published var isViewingHistory: Bool = false

    @Published var isLoggedIn: Bool = false
    @Published var userUin: String = ""
    @Published var likedMids: Set<String> = []

    private var favoritePlaylistId: String? = nil
    private var likingMids: Set<String> = []

    private var activeSearchQuery: String = ""
    private var activeSearchPage: Int = 1
    private var pendingResumeSong: QqSong? = nil
    private var pendingResumeTime: Double = 0
    private var savedLastPlaylistId: String = ""
    private var lastPersistAt: CFTimeInterval = 0
    private var hasLoadedPersistence = false

    private let player = AVPlayer()
    private var endObserver: Any?
    private var lrcLines: [LrcLine] = []
    private var lastLrcIdx: Int = -2
    private var tickTimer: Timer?
    private var usingFallbackClock = false
    private var fallbackStartAt: CFTimeInterval = 0

    private var loginWindow: NSWindow?
    private var loginWebView: WKWebView?
    private var loginTimer: Timer?

    // CoreAudio output device / headphone jack change monitoring
    private let audioRouteQueue = DispatchQueue(label: "com.auraeq.audioRouteMonitor")
    private var monitoredOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var lastOutputDataSource: UInt32 = 0
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceSourceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceJackListenerBlock: AudioObjectPropertyListenerBlock?

    private static var persistenceURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AuraEQ", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("playback_state.json")
    }

    private init() {
        loadPlaybackState()
        player.volume = volume
        refreshLoginState()
        setupRemoteMediaCommands()
        setupAudioRouteMonitor()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.markCurrentSongFinished()
                self?.playNext(fromEnded: true)
            }
        }
        Task {
            await loadPlaylists()
        }
    }

    var currentSong: QqSong? {
        if let active = activeSong { return active }
        guard currentIndex >= 0 && currentIndex < queue.count else { return nil }
        return queue[currentIndex]
    }

    func savedProgress(for mid: String) -> (position: Double, duration: Double)? {
        guard let entry = history.first(where: { $0.song.mid == mid }) else { return nil }
        return (entry.lastPosition, entry.duration)
    }

    private func loadPlaybackState() {
        defer { hasLoadedPersistence = true }
        guard let data = try? Data(contentsOf: Self.persistenceURL),
              let state = try? JSONDecoder().decode(PlaybackPersistence.self, from: data) else {
            return
        }
        history = state.history
        volume = state.volume
        playMode = state.playMode
        savedLastPlaylistId = state.lastPlaylistId
        if let last = state.lastSong {
            activeSong = last
            pendingResumeSong = last
            pendingResumeTime = state.lastPosition
            currentTime = state.lastPosition
            duration = state.lastDuration
        }
    }

    func savePlaybackState() {
        guard hasLoadedPersistence else { return }
        if let song = currentSong {
            updateHistoryProgress(song: song, position: currentTime, duration: duration)
        }
        let state = PlaybackPersistence(
            history: Array(history.prefix(100)),
            lastSong: currentSong,
            lastPosition: currentTime,
            lastDuration: duration,
            lastPlaylistId: activePlaylistId.isEmpty ? savedLastPlaylistId : activePlaylistId,
            volume: volume,
            playMode: playMode
        )
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: Self.persistenceURL, options: .atomic)
        }
    }

    private func recordHistoryPlay(song: QqSong, initialPosition: Double) {
        let existingDur = history.first(where: { $0.song.mid == song.mid })?.duration ?? 0
        history.removeAll(where: { $0.song.mid == song.mid })
        history.insert(
            PlayHistoryEntry(
                song: song,
                lastPosition: initialPosition,
                duration: existingDur,
                playedAt: Date().timeIntervalSince1970
            ),
            at: 0
        )
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
    }

    private func updateHistoryProgress(song: QqSong, position: Double, duration: Double) {
        guard let idx = history.firstIndex(where: { $0.song.mid == song.mid }) else { return }
        history[idx].lastPosition = position
        if duration > 0 {
            history[idx].duration = duration
        }
    }

    private func markCurrentSongFinished() {
        guard let song = currentSong else { return }
        updateHistoryProgress(song: song, position: 0, duration: duration)
        savePlaybackState()
    }

    func selectHistoryView() {
        isViewingHistory = true
        activePlaylistId = ""
        activeSearchQuery = ""
        listTitle = "最近播放"
        isLoadingList = false
        queue = history.map { $0.song }
        totalSongs = queue.count
        hasMore = false
        if let active = activeSong, let idx = queue.firstIndex(where: { $0.mid == active.mid }) {
            currentIndex = idx
        } else {
            currentIndex = -1
        }
    }

    func clearHistory() {
        history.removeAll()
        if isViewingHistory {
            queue = []
            totalSongs = 0
            currentIndex = -1
        }
        savePlaybackState()
    }

    func refreshLoginState() {
        let ck = ConfigStore.shared.config.qqCookie
        isLoggedIn = Self.hasAuthCookie(ck)
        userUin = isLoggedIn ? Self.extractUin(ck) : ""
    }

    @discardableResult
    func refreshCookiesFromStore() async -> String? {
        let header: String = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                let qqCookies = cookies.filter { $0.domain.contains("qq.com") }
                let joined = qqCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                continuation.resume(returning: joined)
            }
        }
        guard Self.hasAuthCookie(header) else { return nil }
        if header != ConfigStore.shared.config.qqCookie {
            ConfigStore.shared.config.qqCookie = header
            refreshLoginState()
        }
        return header
    }

    func logout() {
        ConfigStore.shared.config.qqCookie = ""
        likedMids.removeAll()
        favoritePlaylistId = nil
        refreshLoginState()
        Task { await loadPlaylists() }
    }

    // MARK: - 1-Click Native QR Login Window with Automatic WKHTTPCookieStore Capture
    func openLoginWindow() {
        if let existing = loginWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "登录 QQ 音乐 — 登录成功后自动关闭"
        win.center()
        win.isReleasedWhenClosed = false

        let webCfg = WKWebViewConfiguration()
        webCfg.websiteDataStore = .default()
        let webView = WKWebView(frame: win.contentView!.bounds, configuration: webCfg)
        webView.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(webView)

        if let url = URL(string: "https://y.qq.com/n/ryqq/profile") {
            webView.load(URLRequest(url: url))
        }

        self.loginWindow = win
        self.loginWebView = webView
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        loginTimer?.invalidate()
        loginTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollLoginCookies()
            }
        }
    }

    private func pollLoginCookies() {
        guard let win = loginWindow, win.isVisible, let webView = loginWebView else {
            loginTimer?.invalidate()
            loginTimer = nil
            loginWindow = nil
            loginWebView = nil
            return
        }

        // Native async WKHTTPCookieStore read — captures all qq.com cookies including HttpOnly qm_keyst!
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let qqCookies = cookies.filter { $0.domain.contains("qq.com") }
            let header = qqCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            if Self.hasAuthCookie(header) {
                Task { @MainActor in
                    guard let self = self else { return }
                    ConfigStore.shared.config.qqCookie = header
                    self.refreshLoginState()
                    self.loginTimer?.invalidate()
                    self.loginTimer = nil
                    self.loginWindow?.close()
                    self.loginWindow = nil
                    self.loginWebView = nil
                    await self.loadPlaylists()
                }
            }
        }
    }

    // MARK: - Playlists & Search (100% Async URLSession)
    func loadPlaylists() async {
        var result: [QqPlaylist] = []
        let cookie = ConfigStore.shared.config.qqCookie

        if Self.hasAuthCookie(cookie) {
            // 1. Personalized "猜你喜欢" (Personal Radio id=99) & "每日30首" (Daily 30)
            result.append(QqPlaylist(id: "__guess_you_like__", name: "猜你喜欢", count: 0))
            if let dailyId = await fetchDaily30PlaylistId(cookie: cookie) {
                result.append(QqPlaylist(id: dailyId, name: "每日30首", count: 30))
            }

            let uin = Self.extractUin(cookie)
            if let url = URL(string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&reqfrom=1&userid=\(uin)&format=json"),
               let data = await fetchData(url: url, cookie: cookie),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = json["data"] as? [String: Any] {
                if let mymusic = d["mymusic"] as? [[String: Any]] {
                    for (idx, m) in mymusic.enumerated() {
                        let id = Self.idString(m["id"])
                        let title = (m["title"] as? String) ?? "我喜欢"
                        let cnt = (m["num0"] as? Int) ?? 0
                        if !id.isEmpty && id != "0" && !result.contains(where: { $0.id == id }) {
                            if idx == 0 || title == "我喜欢" {
                                favoritePlaylistId = id
                            }
                            result.append(QqPlaylist(id: id, name: title, count: cnt))
                        }
                    }
                }
                if let mydiss = (d["mydiss"] as? [String: Any])?["list"] as? [[String: Any]] {
                    for item in mydiss {
                        let id = Self.idString(item["dissid"])
                        let title = (item["title"] as? String) ?? ""
                        if !id.isEmpty && !title.isEmpty && !result.contains(where: { $0.id == id }) {
                            result.append(QqPlaylist(id: id, name: title, count: 0))
                        }
                    }
                }
            }
        }

        let featured: [(String, String)] = [
            ("7382629476", "热歌精选"),
            ("8801476444", "深夜氛围"),
            ("7217720898", "华语经典"),
        ]
        for (id, name) in featured where !result.contains(where: { $0.id == id }) {
            result.append(QqPlaylist(id: id, name: name, count: 0))
        }

        self.playlists = result
        if let favId = favoritePlaylistId, Self.hasAuthCookie(cookie) {
            Task { await refreshLikedMids(disstid: favId) }
        } else if !Self.hasAuthCookie(cookie) {
            likedMids.removeAll()
        }
        if queue.isEmpty {
            if !savedLastPlaylistId.isEmpty, let savedPl = result.first(where: { $0.id == savedLastPlaylistId }) {
                await selectPlaylist(savedPl)
            } else if let first = result.first {
                await selectPlaylist(first)
            }
        }
    }

    func selectPlaylist(_ pl: QqPlaylist) async {
        isViewingHistory = false
        activePlaylistId = pl.id
        savedLastPlaylistId = pl.id
        activeSearchQuery = ""
        listTitle = pl.name
        isLoadingList = true
        queue = []
        currentIndex = -1
        totalSongs = 0
        hasMore = false

        if pl.id == "__guess_you_like__" {
            let songs = await fetchGuessYouLike(firstPlay: true)
            queue = songs
            totalSongs = songs.count
            hasMore = !songs.isEmpty
        } else {
            let page = await fetchPlaylistPage(disstid: pl.id, offset: 0, limit: 50)
            queue = page.songs
            totalSongs = page.total
            hasMore = page.hasMore
        }
        if let active = activeSong, let idx = queue.firstIndex(where: { $0.mid == active.mid }) {
            currentIndex = idx
        }
        isLoadingList = false
        savePlaybackState()
    }

    func search(_ rawQuery: String) async {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isViewingHistory = false
        activePlaylistId = ""
        activeSearchQuery = q
        activeSearchPage = 1
        listTitle = "搜索 · \(q)"
        isLoadingList = true
        queue = []
        currentIndex = -1
        totalSongs = 0
        hasMore = false

        let page = await fetchSearchPage(query: q, page: 1)
        queue = page.songs
        totalSongs = page.total
        hasMore = page.hasMore
        if let active = activeSong, let idx = queue.firstIndex(where: { $0.mid == active.mid }) {
            currentIndex = idx
        }
        isLoadingList = false
    }

    func loadMore() async {
        guard hasMore && !isLoadingList else { return }
        isLoadingList = true
        if activePlaylistId == "__guess_you_like__" {
            let more = await fetchGuessYouLike(firstPlay: false)
            let existing = Set(queue.map { $0.mid })
            let unique = more.filter { !existing.contains($0.mid) }
            queue.append(contentsOf: unique)
            totalSongs = queue.count
            hasMore = !more.isEmpty
        } else if !activePlaylistId.isEmpty {
            let page = await fetchPlaylistPage(disstid: activePlaylistId, offset: queue.count, limit: 50)
            queue.append(contentsOf: page.songs)
            totalSongs = page.total
            hasMore = page.hasMore
        } else if !activeSearchQuery.isEmpty {
            activeSearchPage += 1
            let page = await fetchSearchPage(query: activeSearchQuery, page: activeSearchPage)
            queue.append(contentsOf: page.songs)
            totalSongs = page.total
            hasMore = page.hasMore
        }
        isLoadingList = false
    }

    // MARK: - Playback & LRC Sync
    func playIndex(_ idx: Int, resumeAt: Double? = nil) async {
        guard !queue.isEmpty else { return }
        currentIndex = ((idx % queue.count) + queue.count) % queue.count
        let song = queue[currentIndex]

        // If clicking a track from history (or resuming a saved song), restore its saved progress
        var targetSeek: Double = resumeAt ?? 0
        if resumeAt == nil && isViewingHistory,
           let saved = savedProgress(for: song.mid),
           saved.position > 5,
           saved.duration <= 0 || saved.position < saved.duration - 8 {
            targetSeek = saved.position
        }

        await playSong(song, resumeAt: targetSeek)
    }

    private func playSong(_ song: QqSong, resumeAt: Double = 0) async {
        activeSong = song
        pendingResumeSong = nil
        pendingResumeTime = 0
        notice = ""
        lrcLines = []
        lastLrcIdx = -2
        currentTime = resumeAt

        recordHistoryPlay(song: song, initialPosition: resumeAt)
        if isViewingHistory {
            queue = history.map { $0.song }
            totalSongs = queue.count
            currentIndex = 0
        }
        savePlaybackState()

        async let lrcRaw = fetchLyric(songmid: song.mid)
        async let playURL = fetchPlayURL(songmid: song.mid)

        let raw = await lrcRaw
        self.lrcLines = Self.parseLrc(raw)

        if let urlStr = await playURL, let url = URL(string: urlStr) {
            usingFallbackClock = false
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            if resumeAt > 1 {
                await player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
            }
            player.play()
            isPlaying = true
            DesktopWallpaperManager.shared.setLyricsActive(true)
            updateNowPlayingInfo()
            startPlaybackClock()
        } else {
            player.pause()
            usingFallbackClock = true
            fallbackStartAt = CACurrentMediaTime() - resumeAt
            isPlaying = false
            notice = "需要登录 QQ 音乐 VIP 播放完整音源（歌词已同步）"
            startPlaybackClock()
        }
    }

    func togglePlayPause() {
        // Resume the persisted song & exact progress on first Play after app restart
        if let resumeSong = pendingResumeSong, player.currentItem == nil {
            let sec = pendingResumeTime
            Task { await playSong(resumeSong, resumeAt: sec) }
            return
        }
        if queue.isEmpty && activeSong == nil { return }
        if player.currentItem == nil {
            if currentIndex >= 0 && currentIndex < queue.count {
                Task { await playIndex(currentIndex) }
            } else if !queue.isEmpty {
                Task { await playIndex(0) }
            }
            return
        }
        guard !usingFallbackClock else { return }
        if isPlaying {
            pausePlayback()
        } else {
            player.play()
            isPlaying = true
            DesktopWallpaperManager.shared.setLyricsActive(true)
            updateNowPlayingInfo()
        }
    }

    func pausePlayback(reason: String? = nil) {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        DesktopWallpaperManager.shared.setLyricsActive(false)
        savePlaybackState()
        updateNowPlayingInfo()
        if let reason, !reason.isEmpty {
            notice = reason
        }
    }

    // MARK: - Auto-Pause on Headphone Unplug or Output Device Change
    private func setupAudioRouteMonitor() {
        let initialDevice = Self.queryDefaultOutputDeviceID()
        monitoredOutputDeviceID = initialDevice
        lastOutputDataSource = Self.queryOutputDataSource(deviceID: initialDevice)
        attachPerDeviceRouteListeners(deviceID: initialDevice)

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleDefaultOutputDeviceChanged()
            }
        }
        defaultOutputListenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            audioRouteQueue,
            block
        )
    }

    private func handleDefaultOutputDeviceChanged() {
        let newDevice = Self.queryDefaultOutputDeviceID()
        let oldDevice = monitoredOutputDeviceID
        guard newDevice != oldDevice else { return }

        detachPerDeviceRouteListeners(deviceID: oldDevice)
        monitoredOutputDeviceID = newDevice
        lastOutputDataSource = Self.queryOutputDataSource(deviceID: newDevice)
        attachPerDeviceRouteListeners(deviceID: newDevice)

        if oldDevice != AudioDeviceID(kAudioObjectUnknown) {
            pausePlayback(reason: "音频输出设备已切换，已自动暂停")
        }
    }

    private func attachPerDeviceRouteListeners(deviceID: AudioDeviceID) {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }

        var sourceAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &sourceAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.monitoredOutputDeviceID == deviceID else { return }
                    let newSource = Self.queryOutputDataSource(deviceID: deviceID)
                    if newSource != self.lastOutputDataSource {
                        self.lastOutputDataSource = newSource
                        self.pausePlayback(reason: "耳机/外放设备已切换，已自动暂停")
                    }
                }
            }
            deviceSourceListenerBlock = block
            AudioObjectAddPropertyListenerBlock(deviceID, &sourceAddr, audioRouteQueue, block)
        }

        var jackAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyJackIsConnected,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &jackAddr) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.monitoredOutputDeviceID == deviceID else { return }
                    self.pausePlayback(reason: "耳机插孔状态变化，已自动暂停")
                }
            }
            deviceJackListenerBlock = block
            AudioObjectAddPropertyListenerBlock(deviceID, &jackAddr, audioRouteQueue, block)
        }
    }

    private func detachPerDeviceRouteListeners(deviceID: AudioDeviceID) {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }
        if let block = deviceSourceListenerBlock {
            var sourceAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &sourceAddr, audioRouteQueue, block)
            deviceSourceListenerBlock = nil
        }
        if let block = deviceJackListenerBlock {
            var jackAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyJackIsConnected,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &jackAddr, audioRouteQueue, block)
            deviceJackListenerBlock = nil
        }
    }

    private nonisolated static func queryDefaultOutputDeviceID() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )
        return status == noErr ? devID : AudioDeviceID(kAudioObjectUnknown)
    }

    private nonisolated static func queryOutputDataSource(deviceID: AudioDeviceID) -> UInt32 {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return 0 }
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &source)
        return status == noErr ? source : 0
    }

    func playNext(fromEnded: Bool = false) {
        guard !queue.isEmpty else { return }
        if fromEnded && playMode == .single {
            Task { await playIndex(currentIndex) }
            return
        }
        if playMode == .shuffle && queue.count > 1 {
            var next = currentIndex
            while next == currentIndex { next = Int.random(in: 0..<queue.count) }
            Task { await playIndex(next) }
        } else {
            Task { await playIndex(currentIndex + 1) }
        }
    }

    func playPrev() {
        guard !queue.isEmpty else { return }
        if playMode == .shuffle && queue.count > 1 {
            Task { await playIndex(Int.random(in: 0..<queue.count)) }
        } else {
            Task { await playIndex(currentIndex - 1) }
        }
    }

    func seek(to ratio: Double) {
        guard !usingFallbackClock, duration > 0 else { return }
        let sec = max(0, min(duration, ratio * duration))
        if player.currentItem != nil {
            player.seek(to: CMTime(seconds: sec, preferredTimescale: 600))
        } else if pendingResumeSong != nil {
            pendingResumeTime = sec
        }
        currentTime = sec
        updateNowPlayingInfo()
        savePlaybackState()
    }

    // MARK: - macOS Hardware Media Keys (F7/F8/F9, AirPods, Control Center Now Playing)
    private func setupRemoteMediaCommands() {
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.togglePlayPause()
            }
            return .success
        }

        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.playNext(fromEnded: false)
            }
            return .success
        }

        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.playPrev()
            }
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                guard let self = self, self.duration > 0 else { return }
                self.seek(to: posEvent.positionTime / self.duration)
            }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let song = currentSong else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.name,
            MPMediaItemPropertyArtist: song.singer,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    private func startPlaybackClock() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncClockAndLyrics()
            }
        }
    }

    private func syncClockAndLyrics() {
        let cur: Double
        let dur: Double
        if usingFallbackClock {
            cur = CACurrentMediaTime() - fallbackStartAt
            dur = (lrcLines.last?.time ?? 180) + 5
        } else {
            let ct = player.currentTime().seconds
            cur = ct.isFinite ? max(0, ct) : 0
            let dt = player.currentItem?.duration.seconds ?? 0
            dur = dt.isFinite ? max(0, dt) : 0
        }
        self.currentTime = cur
        self.duration = dur
        if Int(cur) != Int(cur - 0.14) {
            updateNowPlayingInfo()
        }
        let now = CACurrentMediaTime()
        if now - lastPersistAt >= 3.0 {
            lastPersistAt = now
            savePlaybackState()
        }

        guard !lrcLines.isEmpty else { return }
        var idx = -1
        for i in 0..<lrcLines.count {
            if lrcLines[i].time <= cur + 0.15 { idx = i } else { break }
        }
        guard idx != lastLrcIdx else { return }
        lastLrcIdx = idx

        let text = idx >= 0 ? lrcLines[idx].text : ""
        let prev = idx > 0 ? lrcLines[idx - 1].text : ""
        let next = (idx >= 0 && idx + 1 < lrcLines.count) ? lrcLines[idx + 1].text : ""
        let songLabel = currentSong.map { "\($0.name) - \($0.singer)" } ?? ""
        DesktopWallpaperManager.shared.updateLyric(text: text, prev: prev, next: next, song: songLabel)
    }

    // MARK: - Like / Unlike ("我喜欢")
    func isLiked(_ song: QqSong) -> Bool {
        likedMids.contains(song.mid)
    }

    func toggleLike(_ song: QqSong) async {
        let cookie = ConfigStore.shared.config.qqCookie
        guard Self.hasAuthCookie(cookie) else {
            notice = "请先登录 QQ 音乐后再喜欢或取消喜欢歌曲"
            return
        }
        guard !likingMids.contains(song.mid) else { return }
        likingMids.insert(song.mid)
        defer { likingMids.remove(song.mid) }

        let wasLiked = likedMids.contains(song.mid)
        let shouldLike = !wasLiked

        // Optimistic UI update
        if shouldLike {
            likedMids.insert(song.mid)
        } else {
            likedMids.remove(song.mid)
        }

        // Resolve numeric songId/songType (required by PlaylistDetailWrite)
        var resolvedId = song.songId
        var resolvedType = song.songType
        if resolvedId <= 0 {
            let detail = await fetchSongDetail(songmid: song.mid)
            resolvedId = detail.songId
            resolvedType = detail.songType
        }
        guard resolvedId > 0 else {
            // Revert on lookup failure
            if wasLiked { likedMids.insert(song.mid) } else { likedMids.remove(song.mid) }
            notice = "未能获取歌曲 ID，\(shouldLike ? "喜欢" : "取消喜欢")失败"
            return
        }

        var result = await setFavoriteSong(songId: resolvedId, songmid: song.mid, songType: resolvedType, like: shouldLike, cookie: cookie)
        if !result.ok, let refreshedCookie = await refreshCookiesFromStore(), refreshedCookie != cookie {
            result = await setFavoriteSong(songId: resolvedId, songmid: song.mid, songType: resolvedType, like: shouldLike, cookie: refreshedCookie)
        }
        guard result.ok else {
            if wasLiked { likedMids.insert(song.mid) } else { likedMids.remove(song.mid) }
            let detail = result.error.map { " (\($0))" } ?? ""
            notice = "\(shouldLike ? "喜欢" : "取消喜欢")失败\(detail)"
            return
        }
        notice = ""

        // Update cached songId on matching entries in queue & activeSong
        if let idx = queue.firstIndex(where: { $0.mid == song.mid }), queue[idx].songId <= 0 {
            queue[idx].songId = resolvedId
            queue[idx].songType = resolvedType
        }
        if activeSong?.mid == song.mid, activeSong?.songId ?? 0 <= 0 {
            activeSong?.songId = resolvedId
            activeSong?.songType = resolvedType
        }

        // Keep "我喜欢" playlist count & queue synchronized without interrupting playback
        if let favId = favoritePlaylistId {
            if let pIdx = playlists.firstIndex(where: { $0.id == favId }) {
                let p = playlists[pIdx]
                let nextCount = max(0, p.count + (shouldLike ? 1 : -1))
                playlists[pIdx] = QqPlaylist(id: p.id, name: p.name, count: nextCount)
            }
            if activePlaylistId == favId && !isViewingHistory {
                if shouldLike {
                    if !queue.contains(where: { $0.mid == song.mid }) {
                        var updated = song
                        updated.songId = resolvedId
                        updated.songType = resolvedType
                        queue.insert(updated, at: 0)
                        totalSongs += 1
                        if currentIndex >= 0 { currentIndex += 1 }
                    }
                } else if let rmIdx = queue.firstIndex(where: { $0.mid == song.mid }) {
                    queue.remove(at: rmIdx)
                    totalSongs = max(0, totalSongs - 1)
                    if currentIndex == rmIdx {
                        currentIndex = -1
                    } else if currentIndex > rmIdx {
                        currentIndex -= 1
                    }
                }
            }
        }
    }

    private func refreshLikedMids(disstid: String) async {
        guard let url = URL(string: "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=1&disstid=\(disstid)&format=json"),
              let data = await fetchData(url: url, cookie: ConfigStore.shared.config.qqCookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["songlist"] as? [[String: Any]] else {
            return
        }
        var mids = Set<String>()
        mids.reserveCapacity(list.count)
        for item in list {
            let mid = (item["songmid"] as? String) ?? (item["mid"] as? String) ?? ""
            if !mid.isEmpty {
                mids.insert(mid)
            }
        }
        self.likedMids = mids
    }

    private func fetchSongDetail(songmid: String) async -> (songId: Int, songType: Int) {
        let cookie = ConfigStore.shared.config.qqCookie
        let uin = Self.extractUin(cookie)
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": uin],
            "song": [
                "module": "music.pf_song_detail_svr",
                "method": "get_song_detail_yqq",
                "param": ["song_mid": songmid, "song_type": 0]
            ]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let track = ((json["song"] as? [String: Any])?["data"] as? [String: Any])?["track_info"] as? [String: Any] else {
            return (0, 0)
        }
        let sid = Self.intValue(track["id"])
        let stype = Self.intValue(track["type"])
        return (sid, stype)
    }

    private func setFavoriteSong(songId: Int, songmid: String, songType: Int, like: Bool, cookie: String) async -> (ok: Bool, error: String?) {
        if like {
            let legacy = await setFavoriteSongLegacy(songId: songId, songmid: songmid, songType: songType, like: true, cookie: cookie)
            if legacy.ok {
                return (true, nil)
            }
            return (false, "legacy=\(legacy.error ?? "unknown")")
        }
        let uin = Self.extractUin(cookie)
        let gtk = Self.extractGtk(cookie)
        let key = Self.extractAuthKey(cookie)
        let param: [String: Any] = [
            "dirId": 201,
            "bFmtUtf8": true,
            "v_songInfo": [
                ["songId": songId, "songType": songType]
            ]
        ]
        let payload: [String: Any] = [
            "comm": [
                "ct": 24,
                "cv": 4747474,
                "platform": "yqq.json",
                "uin": uin,
                "g_tk": gtk,
                "authst": key
            ],
            "req_0": [
                "module": "music.musicasset.PlaylistDetailWrite",
                "method": like ? "AddSonglist" : "DelSonglist",
                "param": param
            ]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg?g_tk=\(gtk)"),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return (false, "请求构造失败")
        }
        guard let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie) else {
            return (false, "网络请求失败")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, "响应解析失败")
        }
        let topCode = json["code"] as? Int ?? -1
        if topCode != 0 {
            return (false, "code=\(topCode)")
        }
        guard let req0 = json["req_0"] as? [String: Any] else {
            return (false, "缺少 req_0")
        }
        let reqCode = req0["code"] as? Int ?? -1
        if reqCode != 0 {
            let legacy = await setFavoriteSongLegacy(songId: songId, songmid: songmid, songType: songType, like: like, cookie: cookie)
            if legacy.ok {
                return (true, nil)
            }
            let legacyErr = legacy.error.map { ", legacy=\($0)" } ?? ""
            return (false, "req0.code=\(reqCode)\(legacyErr)")
        }
        let reqData = req0["data"] as? [String: Any]
        let retCode = reqData?["retCode"] as? Int ?? 0
        if retCode != 0 {
            let legacy = await setFavoriteSongLegacy(songId: songId, songmid: songmid, songType: songType, like: like, cookie: cookie)
            if legacy.ok {
                return (true, nil)
            }
            let legacyErr = legacy.error.map { ", legacy=\($0)" } ?? ""
            let msg = (reqData?["message"] as? String) ?? (reqData?["msg"] as? String) ?? ""
            return (false, (msg.isEmpty ? "retCode=\(retCode)" : "retCode=\(retCode) \(msg)") + legacyErr)
        }
        return (true, nil)
    }

    private func setFavoriteSongLegacy(songId: Int, songmid: String, songType: Int, like: Bool, cookie: String) async -> (ok: Bool, error: String?) {
        let gtk = Self.extractGtk(cookie)
        let uin = Self.extractUin(cookie)
        let urlStr: String
        let formBody: String
        if like {
            urlStr = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_music_add2songdir.fcg?g_tk=\(gtk)&g_tk_new_20200303=\(gtk)"
            let params: [String: String] = [
                "loginUin": uin,
                "hostUin": "0",
                "format": "json",
                "inCharset": "utf8",
                "outCharset": "utf-8",
                "notice": "0",
                "platform": "yqq.post",
                "needNewCode": "0",
                "uin": uin,
                "midlist": songmid,
                "typelist": "13",
                "dirid": "201",
                "addtype": "",
                "formsender": "4",
                "source": "153",
                "r2": "0",
                "r3": "1",
                "utf8": "1",
                "g_tk": "\(gtk)"
            ]
            formBody = params.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        } else {
            urlStr = "https://c.y.qq.com/qzone/fcg-bin/fcg_music_delbatchsong.fcg?g_tk=\(gtk)&g_tk_new_20200303=\(gtk)"
            let params: [String: String] = [
                "loginUin": uin,
                "hostUin": "0",
                "format": "json",
                "inCharset": "utf8",
                "outCharset": "utf-8",
                "notice": "0",
                "platform": "yqq.post",
                "needNewCode": "0",
                "uin": uin,
                "dirid": "201",
                "ids": "\(songId)",
                "source": "103",
                "types": "\(songType)",
                "formsender": "4",
                "flag": "2",
                "utf8": "1",
                "from": "3",
                "g_tk": "\(gtk)"
            ]
            formBody = params.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        }
        guard let url = URL(string: urlStr),
              let body = formBody.data(using: .utf8) else {
            return (false, "bad_url")
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.httpBody = body
        guard let data = try? await URLSession.shared.data(for: req).0 else {
            return (false, "network")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["code"] as? Int else {
            return (false, "parse")
        }
        if code == 0 {
            return (true, nil)
        }
        let msg = (json["msg"] as? String) ?? (json["message"] as? String) ?? ""
        return (false, msg.isEmpty ? "\(code)" : "\(code) \(msg)")
    }

    // MARK: - HTTP Helpers
    private func fetchData(url: URL, method: String = "GET", body: Data? = nil, cookie: String? = nil) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = method
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        if method == "POST", body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let c = cookie, !c.isEmpty {
            req.setValue(c, forHTTPHeaderField: "Cookie")
        }
        req.httpBody = body
        return try? await URLSession.shared.data(for: req).0
    }

    private func fetchDaily30PlaylistId(cookie: String) async -> String? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "daily": [
                "module": "music.recommend.RecommendFeed",
                "method": "get_recommend_feed",
                "param": ["direction": 0, "page": 1, "v_cache": [], "v_uniq": [], "s_num": 0]
            ]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dailyData = (json["daily"] as? [String: Any])?["data"] as? [String: Any],
              let shelves = dailyData["v_shelf"] as? [[String: Any]] else {
            return nil
        }
        for shelf in shelves {
            for niche in (shelf["v_niche"] as? [[String: Any]]) ?? [] {
                for card in (niche["v_card"] as? [[String: Any]]) ?? [] {
                    let title = (card["title"] as? String) ?? ""
                    let id = Self.idString(card["id"])
                    if title.contains("每日30") && !id.isEmpty && id != "0" {
                        return id
                    }
                }
            }
        }
        return nil
    }

    private func fetchGuessYouLike(firstPlay: Bool) async -> [QqSong] {
        let cookie = ConfigStore.shared.config.qqCookie
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "format": "json"],
            "radio": [
                "module": "pf.radiosvr",
                "method": "GetRadiosonglist",
                "param": ["id": 99, "firstplay": firstPlay ? 1 : 0, "num": 20]
            ]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let radioData = (json["radio"] as? [String: Any])?["data"] as? [String: Any],
              let list = radioData["track_list"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            let mid = (item["mid"] as? String) ?? ""
            let name = (item["name"] as? String) ?? (item["title"] as? String) ?? ""
            guard !mid.isEmpty && !name.isEmpty else { return nil }
            let singer = (item["singer"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String }
                .joined(separator: " / ") ?? ""
            return QqSong(
                mid: mid,
                name: name,
                singer: singer,
                songId: Self.intValue(item["id"]),
                songType: Self.intValue(item["type"])
            )
        }
    }

    private func fetchPlaylistPage(disstid: String, offset: Int, limit: Int) async -> (songs: [QqSong], total: Int, hasMore: Bool) {
        guard let url = URL(string: "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&disstid=\(disstid)&song_begin=\(offset)&song_num=\(limit)&format=json"),
              let data = await fetchData(url: url, cookie: ConfigStore.shared.config.qqCookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cd = (json["cdlist"] as? [[String: Any]])?.first else {
            return ([], 0, false)
        }
        let total = (cd["total_song_num"] as? Int) ?? 0
        var songs: [QqSong] = []
        if let list = cd["songlist"] as? [[String: Any]] {
            for item in list {
                let mid = (item["songmid"] as? String) ?? (item["mid"] as? String) ?? ""
                let name = (item["songname"] as? String) ?? (item["name"] as? String) ?? ""
                let singer = (item["singer"] as? [[String: Any]])?
                    .compactMap { $0["name"] as? String }
                    .joined(separator: " / ") ?? ""
                let sid = Self.intValue(item["songid"] ?? item["id"])
                let stype = Self.intValue(item["songtype"] ?? item["type"])
                if !mid.isEmpty && !name.isEmpty {
                    songs.append(QqSong(mid: mid, name: name, singer: singer, songId: sid, songType: stype))
                }
            }
        }
        if disstid == favoritePlaylistId && !songs.isEmpty {
            likedMids.formUnion(songs.map { $0.mid })
        }
        let loaded = offset + songs.count
        return (songs, max(total, loaded), total > loaded && !songs.isEmpty)
    }

    private func fetchSearchPage(query: String, page: Int) async -> (songs: [QqSong], total: Int, hasMore: Bool) {
        let cookie = ConfigStore.shared.config.qqCookie
        let uin = Self.extractUin(cookie)
        let payload: [String: Any] = [
            "comm": ["ct": "19", "cv": "1859", "uin": uin],
            "req": [
                "method": "DoSearchForQQMusicDesktop",
                "module": "music.search.SearchCgiService",
                "param": ["grp": 1, "num_per_page": 30, "page_num": page, "query": query, "search_type": 0]
            ]
        ]
        if let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
           let body = try? JSONSerialization.data(withJSONObject: payload),
           let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let reqData = (json["req"] as? [String: Any])?["data"] as? [String: Any],
           let list = ((reqData["body"] as? [String: Any])?["song"] as? [String: Any])?["list"] as? [[String: Any]],
           !list.isEmpty {
            let total = ((reqData["meta"] as? [String: Any])?["sum"] as? Int) ?? list.count
            let songs: [QqSong] = list.compactMap { item in
                guard let mid = item["mid"] as? String, let name = item["name"] as? String, !mid.isEmpty else { return nil }
                let singer = (item["singer"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: " / ") ?? ""
                return QqSong(
                    mid: mid,
                    name: name,
                    singer: singer,
                    songId: Self.intValue(item["id"]),
                    songType: Self.intValue(item["type"])
                )
            }
            return (songs, total, page * 30 < total && !songs.isEmpty)
        }

        guard page == 1,
              let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?key=\(enc)&format=json"),
              let data = await fetchData(url: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = ((json["data"] as? [String: Any])?["song"] as? [String: Any])?["itemlist"] as? [[String: Any]] else {
            return ([], 0, false)
        }
        let songs: [QqSong] = list.compactMap { item in
            guard let mid = item["mid"] as? String, let name = item["name"] as? String else { return nil }
            return QqSong(mid: mid, name: name, singer: (item["singer"] as? String) ?? "", songId: Self.intValue(item["id"]))
        }
        return (songs, songs.count, false)
    }

    private func fetchLyric(songmid: String) async -> String {
        guard let url = URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=\(songmid)&format=json&nobase64=1"),
              let data = await fetchData(url: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["lyric"] as? String else { return "" }
        return raw
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func fetchPlayURL(songmid: String) async -> String? {
        let cookie = ConfigStore.shared.config.qqCookie
        let uin = Self.extractUin(cookie)
        let payload: [String: Any] = [
            "req_0": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": ["guid": "10000", "songmid": [songmid], "songtype": [0], "uin": uin, "loginflag": 1, "platform": "20"]
            ]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload),
              let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = (json["req_0"] as? [String: Any])?["data"] as? [String: Any],
              let purl = ((d["midurlinfo"] as? [[String: Any]])?.first)?["purl"] as? String,
              !purl.isEmpty else { return nil }
        let sip = (d["sip"] as? [String])?.first ?? "https://ws.stream.qqmusic.qq.com/"
        return sip.replacingOccurrences(of: "http://", with: "https://") + purl
    }

    // MARK: - Static Utilities
    static func hasAuthCookie(_ cookie: String) -> Bool {
        let l = cookie.lowercased()
        return l.contains("qm_keyst=") || l.contains("qqmusic_key=") || l.contains("p_skey=") || l.contains("wxuin=")
    }

    static func extractUin(_ cookie: String) -> String {
        for part in cookie.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces)
            for prefix in ["uin=", "p_uin=", "wxuin="] where kv.hasPrefix(prefix) {
                let digits = kv.dropFirst(prefix.count).filter { $0.isNumber }
                let trimmed = digits.drop { $0 == "0" }
                if !trimmed.isEmpty { return String(trimmed) }
            }
        }
        return "0"
    }

    static func idString(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    static func intValue(_ v: Any?) -> Int {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return 0
    }

    static func extractAuthKey(_ cookie: String) -> String {
        let parts = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        for prefix in ["qm_keyst=", "qqmusic_key=", "p_skey=", "skey="] {
            if let match = parts.first(where: { $0.hasPrefix(prefix) }) {
                let val = String(match.dropFirst(prefix.count))
                if !val.isEmpty { return val }
            }
        }
        return ""
    }

    static func extractGtk(_ cookie: String) -> Int {
        let key = extractAuthKey(cookie)
        var hash: Int64 = 5381
        for scalar in key.unicodeScalars {
            hash = hash &+ Int64(Int32(truncatingIfNeeded: hash) &<< 5) &+ Int64(scalar.value)
        }
        return Int(hash & 0x7fffffff)
    }

    static func parseLrc(_ raw: String) -> [LrcLine] {
        guard let regex = try? NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]"#) else {
            return []
        }
        var out: [LrcLine] = []
        for line in raw.components(separatedBy: .newlines) {
            let ns = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let clean = regex.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                .trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                var ms: Double = 0
                if m.range(at: 3).location != NSNotFound {
                    let frac = ns.substring(with: m.range(at: 3)).padding(toLength: 3, withPad: "0", startingAt: 0)
                    ms = (Double(frac.prefix(3)) ?? 0) / 1000.0
                }
                out.append(LrcLine(time: min * 60 + sec + ms, text: clean))
            }
        }
        return out.sorted { $0.time < $1.time }
    }
}
