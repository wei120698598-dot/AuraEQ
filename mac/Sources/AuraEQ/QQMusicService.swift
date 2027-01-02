import Foundation
import AVFoundation
import AppKit
import SwiftUI
import CoreAudio
import MediaPlayer
import WebKit
import CryptoKit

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
    private var loginTask: Task<Void, Never>?
    private var loginCookieStorage: HTTPCookieStorage?
    private var loginSession: URLSession?
    private var loginNoRedirectSession: URLSession?
    private var qrModel = QQQRLoginModel()

    private struct QQAuthSession: Codable {
        var loginType: String      // "qq" or "wechat"
        var musicId: String
        var musicKey: String
        var refreshKey: String
        var refreshToken: String
        var openId: String
        var unionId: String
        var keyCreatedAt: TimeInterval
        var expiresAt: TimeInterval // unix timestamp (0 if unknown)
    }

    private var authSession: QQAuthSession?
    private var isRefreshingAuth = false
    private var authRefreshTimer: Timer?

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

    private static var authSessionURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AuraEQ", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("qq_auth.json")
    }

    private init() {
        loadPlaybackState()
        loadAuthSession()
        player.volume = volume
        refreshLoginState()
        setupRemoteMediaCommands()
        setupAudioRouteMonitor()
        setupAuthRefreshTimer()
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
            await refreshAuthTokenIfNeeded(force: false)
            await loadPlaylists()
        }
    }

    private func loadAuthSession() {
        guard let data = try? Data(contentsOf: Self.authSessionURL),
              let session = try? JSONDecoder().decode(QQAuthSession.self, from: data) else {
            return
        }
        self.authSession = session
    }

    private func saveAuthSession(_ session: QQAuthSession?) {
        self.authSession = session
        guard let session else {
            try? FileManager.default.removeItem(at: Self.authSessionURL)
            return
        }
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: Self.authSessionURL, options: .atomic)
        }
    }

    private func setupAuthRefreshTimer() {
        authRefreshTimer?.invalidate()
        authRefreshTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshAuthTokenIfNeeded(force: false)
            }
        }
    }

    @discardableResult
    private func persistAuthFromLoginResponse(loginType: String, reqData: [String: Any], cookies: [HTTPCookie]) -> String? {
        let musicKey = (reqData["musickey"] as? String) ?? ""
        let strMusicId = Self.idString(reqData["str_musicid"])
        let musicId = strMusicId.isEmpty ? Self.idString(reqData["musicid"]) : strMusicId
        let refreshKey = (reqData["refresh_key"] as? String) ?? (authSession?.refreshKey ?? "")
        let refreshToken = (reqData["refresh_token"] as? String) ?? (authSession?.refreshToken ?? "")
        let openId = (reqData["openid"] as? String) ?? (authSession?.openId ?? "")
        let unionId = (reqData["unionid"] as? String) ?? (authSession?.unionId ?? "")

        let now = Date().timeIntervalSince1970
        let rawCreated = Double(Self.intValue(reqData["musickeyCreateTime"]))
        let keyCreatedAt = rawCreated > 1_000_000_000 ? rawCreated : now
        let rawExpired = Double(Self.intValue(reqData["expired_at"]))
        let expiresAt: TimeInterval
        if rawExpired > 1_000_000_000 {
            expiresAt = rawExpired
        } else if rawExpired > 0 {
            expiresAt = keyCreatedAt + rawExpired
        } else {
            expiresAt = keyCreatedAt + 3 * 86400
        }

        var header = Self.buildQQCookieHeader(from: cookies)
        var merged: [String: String] = [:]
        for part in header.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces)
            guard let eq = kv.firstIndex(of: "=") else { continue }
            let k = String(kv[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(kv[kv.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !v.isEmpty { merged[k] = v }
        }
        if !musicKey.isEmpty {
            merged["qm_keyst"] = musicKey
            merged["qqmusic_key"] = musicKey
        }
        if !musicId.isEmpty && musicId != "0" && Self.extractUin(header) == "0" {
            merged["uin"] = musicId
        }
        header = merged.keys.sorted().map { "\($0)=\(merged[$0]!)" }.joined(separator: "; ")

        guard Self.hasAuthCookie(header) else { return nil }

        let resolvedKey = !musicKey.isEmpty ? musicKey : Self.extractAuthKey(header)
        let resolvedId = (!musicId.isEmpty && musicId != "0") ? musicId : Self.extractUin(header)
        saveAuthSession(QQAuthSession(
            loginType: loginType,
            musicId: resolvedId,
            musicKey: resolvedKey,
            refreshKey: refreshKey,
            refreshToken: refreshToken,
            openId: openId,
            unionId: unionId,
            keyCreatedAt: keyCreatedAt,
            expiresAt: expiresAt
        ))
        ConfigStore.shared.config.qqCookie = header
        refreshLoginState()
        return header
    }

    @discardableResult
    func refreshAuthTokenIfNeeded(force: Bool = false) async -> Bool {
        guard !isRefreshingAuth else { return false }
        if authSession == nil { loadAuthSession() }
        guard let sess = authSession, (!sess.refreshKey.isEmpty || !sess.refreshToken.isEmpty) else {
            return false
        }

        let now = Date().timeIntervalSince1970
        let nearExpiry = sess.expiresAt > 0 && now >= (sess.expiresAt - 12 * 3600)
        let periodicDue = sess.keyCreatedAt > 0 && (now - sess.keyCreatedAt) >= 20 * 3600
        guard force || nearExpiry || periodicDue else { return false }

        isRefreshingAuth = true
        defer { isRefreshingAuth = false }

        let numericId = Int64(sess.musicId) ?? 0
        let comm: [String: Any]
        let reqModule: String
        let reqMethod: String
        var param: [String: Any] = [
            "musicid": numericId,
            "musickey": sess.musicKey,
            "refresh_key": sess.refreshKey,
            "refresh_token": sess.refreshToken,
            "openid": sess.openId,
        ]
        if sess.loginType == "wechat" {
            comm = ["tmeAppID": "qqmusic", "tmeLoginType": "1", "g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0]
            reqModule = "music.login.LoginServer"
            reqMethod = "Login"
            param["strAppid"] = "wx48db31d50e334801"
            param["unionid"] = sess.unionId
            param["loginMode"] = 2
        } else {
            comm = ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0]
            reqModule = "QQConnectLogin.LoginServer"
            reqMethod = "QQLogin"
            param["expired_in"] = 7776000
            param["strAppid"] = "100497308"
        }

        let payload: [String: Any] = [
            "comm": comm,
            "req": ["module": reqModule, "method": reqMethod, "param": param]
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return false
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        cfg.timeoutIntervalForRequest = 10
        let tempSession = URLSession(configuration: cfg)
        defer { tempSession.invalidateAndCancel() }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        let curCookie = ConfigStore.shared.config.qqCookie
        if !curCookie.isEmpty {
            req.setValue(curCookie, forHTTPHeaderField: "Cookie")
        }

        guard let (data, _) = try? await tempSession.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reqNode = json["req"] as? [String: Any] else {
            return false
        }
        let code = reqNode["code"] as? Int ?? -1
        guard code == 0, let reqData = reqNode["data"] as? [String: Any],
              let newKey = reqData["musickey"] as? String, !newKey.isEmpty else {
            if force && code == 1000 {
                notice = "登录已过期，请重新扫码登录"
            }
            return false
        }

        let cookies = tempSession.configuration.httpCookieStorage?.cookies ?? []
        return persistAuthFromLoginResponse(loginType: sess.loginType, reqData: reqData, cookies: cookies) != nil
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

    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    @discardableResult
    func refreshCookiesFromStore() async -> String? {
        let header: String = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: Self.buildQQCookieHeader(from: cookies))
            }
        }
        guard Self.hasAuthCookie(header) else { return nil }
        if header != ConfigStore.shared.config.qqCookie {
            ConfigStore.shared.config.qqCookie = header
            refreshLoginState()
        }
        return header
    }

    private func clearQQWebData() async {
        let store = WKWebsiteDataStore.default()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.getAllCookies { cookies in
                let qqCookies = cookies.filter { $0.domain.lowercased().contains("qq.com") }
                guard !qqCookies.isEmpty else {
                    continuation.resume()
                    return
                }
                let group = DispatchGroup()
                for ck in qqCookies {
                    group.enter()
                    store.httpCookieStore.delete(ck) { group.leave() }
                }
                group.notify(queue: .main) { continuation.resume() }
            }
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let qqRecords = records.filter { $0.displayName.lowercased().contains("qq.com") }
        if !qqRecords.isEmpty {
            await store.removeData(ofTypes: types, for: qqRecords)
        }
    }

    func logout() {
        ConfigStore.shared.config.qqCookie = ""
        saveAuthSession(nil)
        likedMids.removeAll()
        favoritePlaylistId = nil
        refreshLoginState()
        Task {
            await clearQQWebData()
            await loadPlaylists()
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    @MainActor
    private final class QQQRLoginModel: ObservableObject {
        enum Method: String, CaseIterable {
            case qq = "QQ 登录"
            case wechat = "微信登录"
        }
        enum Phase: Equatable {
            case loading
            case waiting
            case scanned
            case authorizing
            case failed(String)
        }
        @Published var method: Method = .qq
        @Published var qrImage: NSImage? = nil
        @Published var phase: Phase = .loading
    }

    private struct QQQRLoginView: View {
        @ObservedObject var model: QQQRLoginModel
        let onRefresh: () -> Void
        let onSwitchMethod: (QQQRLoginModel.Method) -> Void

        var body: some View {
            VStack(spacing: 14) {
                Text(model.method == .qq ? "QQ 扫码登录" : "微信扫码登录")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)

                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.32), radius: 14, y: 6)

                    if let img = model.qrImage {
                        Image(nsImage: img)
                            .interpolation(model.method == .qq ? .none : .high)
                            .resizable()
                            .scaledToFit()
                            .padding(model.method == .qq ? 14 : 6)
                            .opacity((model.phase == .waiting || model.phase == .scanned) ? 1.0 : 0.16)
                    }

                    switch model.phase {
                    case .loading:
                        ProgressView()
                            .controlSize(.regular)
                    case .waiting:
                        EmptyView()
                    case .scanned:
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.68))
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(Color(red: 0.22, green: 0.85, blue: 0.56))
                            Text("已扫码")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("请在手机上确认")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    case .authorizing:
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.72))
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(.white)
                            Text("正在登录…")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white)
                        }
                    case .failed:
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.76))
                        Button(action: onRefresh) {
                            VStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 24, weight: .medium))
                                Text("点击重试")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 210, height: 210)

                VStack(spacing: 5) {
                    Text(statusText)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)

                    if case .waiting = model.phase {
                        Button("刷新二维码", action: onRefresh)
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(red: 0.34, green: 0.84, blue: 1.0))
                    }
                }
                .frame(height: 38)

                // Segmented switcher: QQ / WeChat
                HStack(spacing: 4) {
                    ForEach(QQQRLoginModel.Method.allCases, id: \.self) { m in
                        let selected = (model.method == m)
                        Button {
                            guard !selected else { return }
                            onSwitchMethod(m)
                        } label: {
                            Text(m.rawValue)
                                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .white : .white.opacity(0.58))
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background(
                                    selected ? Color.white.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 18)
            .frame(width: 300, height: 392)
            .background(Color(red: 20/255, green: 22/255, blue: 28/255))
        }

        private var statusText: String {
            switch model.phase {
            case .loading: return "正在获取登录二维码…"
            case .waiting:
                return model.method == .qq ? "打开手机 QQ 扫一扫登录" : "打开微信扫一扫登录"
            case .scanned: return "等待手机端确认授权…"
            case .authorizing: return "正在同步账号鉴权信息…"
            case .failed(let msg): return msg
            }
        }
    }

    private static func ptqrToken(_ qrsig: String) -> Int {
        var t: Int64 = 0
        for b in qrsig.utf8 {
            t = (t &+ (t &<< 5) &+ Int64(b)) & 0x7fffffff
        }
        return Int(t)
    }

    private static func parsePtuiCB(_ body: String) -> [String] {
        guard let start = body.range(of: "ptuiCB(")?.upperBound,
              let end = body[start...].range(of: ")") else { return [] }
        let inner = String(body[start..<end.lowerBound])
        var args: [String] = []
        var i = inner.startIndex
        while i < inner.endIndex {
            if inner[i] == "'" {
                let s = inner.index(after: i)
                if let e = inner[s...].firstIndex(of: "'") {
                    args.append(String(inner[s..<e]))
                    i = inner.index(after: e)
                    continue
                }
            }
            i = inner.index(after: i)
        }
        return args
    }

    private static func formEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func cleanupLoginUI() {
        loginTask?.cancel()
        loginTask = nil
        loginSession?.invalidateAndCancel()
        loginSession = nil
        loginNoRedirectSession?.invalidateAndCancel()
        loginNoRedirectSession = nil
        loginCookieStorage = nil
        loginWindow?.close()
        loginWindow = nil
    }

    private func resetLoginSessions() -> (HTTPCookieStorage, URLSession, URLSession) {
        loginSession?.invalidateAndCancel()
        loginNoRedirectSession?.invalidateAndCancel()
        let cfg1 = URLSessionConfiguration.ephemeral
        cfg1.httpShouldSetCookies = true
        cfg1.httpCookieAcceptPolicy = .always
        cfg1.timeoutIntervalForRequest = 10
        let normal = URLSession(configuration: cfg1)
        let storage = normal.configuration.httpCookieStorage ?? HTTPCookieStorage()

        let cfg2 = URLSessionConfiguration.ephemeral
        cfg2.httpCookieStorage = storage
        cfg2.httpShouldSetCookies = true
        cfg2.httpCookieAcceptPolicy = .always
        cfg2.timeoutIntervalForRequest = 10
        let noRedir = URLSession(configuration: cfg2, delegate: NoRedirectDelegate(), delegateQueue: nil)

        self.loginCookieStorage = storage
        self.loginSession = normal
        self.loginNoRedirectSession = noRedir
        return (storage, normal, noRedir)
    }

    // MARK: - 1-Click Pure Native QQ / WeChat QR Login Popup (zero WebKit!)
    func openLoginWindow(clearExisting: Bool = true) {
        if let existing = loginWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        cleanupLoginUI()
        qrModel = QQQRLoginModel()

        let view = QQQRLoginView(
            model: qrModel,
            onRefresh: { [weak self] in
                self?.startActiveLoginFlow(clearLegacyWebData: false)
            },
            onSwitchMethod: { [weak self] nextMethod in
                guard let self = self else { return }
                self.qrModel.method = nextMethod
                self.qrModel.qrImage = nil
                self.startActiveLoginFlow(clearLegacyWebData: false)
            }
        )
        let host = NSHostingController(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 392),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.backgroundColor = NSColor(srgbRed: 20/255, green: 22/255, blue: 28/255, alpha: 1.0)
        win.contentViewController = host
        win.center()
        win.isReleasedWhenClosed = false

        self.loginWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        startActiveLoginFlow(clearLegacyWebData: clearExisting)
    }

    private func startActiveLoginFlow(clearLegacyWebData: Bool) {
        if qrModel.method == .wechat {
            startWeChatQRLoginFlow(clearLegacyWebData: clearLegacyWebData)
        } else {
            startNativeQRLoginFlow(clearLegacyWebData: clearLegacyWebData)
        }
    }

    private static func regexFirstGroup(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges >= 2,
              let range = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func startWeChatQRLoginFlow(clearLegacyWebData: Bool = false) {
        loginTask?.cancel()
        qrModel.phase = .loading

        loginTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            if clearLegacyWebData {
                await self.clearQQWebData()
            }
            guard !Task.isCancelled, self.loginWindow?.isVisible == true else { return }

            let (storage, session, _) = self.resetLoginSessions()
            let wxConnectStr = "https://open.weixin.qq.com/connect/qrconnect?appid=wx48db31d50e334801&redirect_uri=https%3A%2F%2Fy.qq.com%2Fportal%2Fwx_redirect.html%3Flogin_type%3D2%26surl%3Dhttps%253A%252F%252Fy.qq.com%252F&response_type=code&scope=snsapi_login&state=STATE"
            guard let wxConnectURL = URL(string: wxConnectStr) else {
                self.qrModel.phase = .failed("微信登录地址无效")
                return
            }

            var pageReq = URLRequest(url: wxConnectURL, cachePolicy: .reloadIgnoringLocalCacheData)
            pageReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            pageReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")

            guard let (pageData, _) = try? await session.data(for: pageReq),
                  let html = String(data: pageData, encoding: .utf8),
                  let uuid = Self.regexFirstGroup(#"/connect/qrcode/([A-Za-z0-9_-]+)"#, in: html),
                  let qrImgURL = URL(string: "https://open.weixin.qq.com/connect/qrcode/\(uuid)") else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("获取微信二维码失败，请重试")
                return
            }

            var imgReq = URLRequest(url: qrImgURL, cachePolicy: .reloadIgnoringLocalCacheData)
            imgReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            imgReq.setValue(wxConnectStr, forHTTPHeaderField: "Referer")

            guard let (imgData, _) = try? await session.data(for: imgReq),
                  let image = NSImage(data: imgData) else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("加载微信二维码失败，请重试")
                return
            }

            guard !Task.isCancelled, self.loginWindow?.isVisible == true else { return }
            self.qrModel.qrImage = image
            self.qrModel.phase = .waiting

            // Long-poll WeChat QR scan status (408 = waiting, 404 = scanned, 405 = confirmed)
            var lastCode = "408"
            var wxCode: String? = nil
            while !Task.isCancelled, self.loginWindow?.isVisible == true {
                let ts = Int(Date().timeIntervalSince1970 * 1000)
                guard let lpURL = URL(string: "https://lp.open.weixin.qq.com/connect/l/qrconnect?uuid=\(uuid)&last=\(lastCode)&_=\(ts)") else { break }
                var lpReq = URLRequest(url: lpURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 32)
                lpReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
                lpReq.setValue(wxConnectStr, forHTTPHeaderField: "Referer")

                do {
                    let (lpData, _) = try await session.data(for: lpReq)
                    guard let lpText = String(data: lpData, encoding: .utf8) else { continue }
                    let errCode = Self.regexFirstGroup(#"wx_errcode\s*=\s*(\d+)"#, in: lpText) ?? ""
                    let codeVal = Self.regexFirstGroup(#"wx_code\s*=\s*'([^']*)'"#, in: lpText) ?? ""
                    switch errCode {
                    case "408":
                        lastCode = "408"
                        if self.qrModel.phase != .waiting { self.qrModel.phase = .waiting }
                    case "404":
                        lastCode = "404"
                        if self.qrModel.phase != .scanned { self.qrModel.phase = .scanned }
                    case "403":
                        self.qrModel.phase = .failed("已在手机上取消授权")
                        return
                    case "402", "500":
                        self.startWeChatQRLoginFlow(clearLegacyWebData: false)
                        return
                    case "405":
                        wxCode = codeVal
                        break
                    default:
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    if wxCode != nil { break }
                } catch {
                    if let urlErr = error as? URLError, urlErr.code == .timedOut {
                        continue // normal long-poll timeout
                    }
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }

            guard let code = wxCode, !code.isEmpty, !Task.isCancelled else { return }
            self.qrModel.phase = .authorizing

            // Exchange wx_code using QQ Music's exact wx_redirect.html LoginServer.Login payload
            let payload: [String: Any] = [
                "comm": ["tmeAppID": "qqmusic", "tmeLoginType": "1", "g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0],
                "req": [
                    "module": "music.login.LoginServer",
                    "method": "Login",
                    "param": ["strAppid": "wx48db31d50e334801", "code": code]
                ]
            ]
            guard let musicuURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
                  let body = try? JSONSerialization.data(withJSONObject: payload) else {
                self.qrModel.phase = .failed("微信登录请求构造失败")
                return
            }
            var loginReq = URLRequest(url: musicuURL, cachePolicy: .reloadIgnoringLocalCacheData)
            loginReq.httpMethod = "POST"
            loginReq.httpBody = body
            loginReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            loginReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            loginReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            loginReq.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")

            guard let (loginData, _) = try? await session.data(for: loginReq),
                  let loginJSON = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any],
                  let reqNode = loginJSON["req"] as? [String: Any],
                  (reqNode["code"] as? Int ?? -1) == 0 else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("换取音乐票据失败，请重试")
                return
            }

            let reqData = (reqNode["data"] as? [String: Any]) ?? [:]
            guard self.persistAuthFromLoginResponse(loginType: "wechat", reqData: reqData, cookies: storage.cookies ?? []) != nil else {
                self.qrModel.phase = .failed("未收到有效音乐登录态")
                return
            }
            self.cleanupLoginUI()
            await self.loadPlaylists()
        }
    }

    private func startNativeQRLoginFlow(clearLegacyWebData: Bool = false) {
        loginTask?.cancel()
        qrModel.phase = .loading

        loginTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            if clearLegacyWebData {
                await self.clearQQWebData()
            }
            guard !Task.isCancelled, self.loginWindow?.isVisible == true else { return }

            let (storage, session, noRedir) = self.resetLoginSessions()
            let redirectURI = "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https%3A%2F%2Fy.qq.com%2F"

            // 1. Seed OAuth session & fetch official QQ QR PNG
            let qrRand = Double.random(in: 0.0001...0.9999)
            guard let qrURL = URL(string: "https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=\(qrRand)&daid=383&pt_3rd_aid=100497308") else {
                self.qrModel.phase = .failed("二维码地址无效")
                return
            }
            var qrReq = URLRequest(url: qrURL, cachePolicy: .reloadIgnoringLocalCacheData)
            qrReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            qrReq.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")

            guard let (qrData, _) = try? await session.data(for: qrReq),
                  let image = NSImage(data: qrData) else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("获取二维码失败，请重试")
                return
            }
            guard let qrsig = storage.cookies?.first(where: { $0.name == "qrsig" })?.value, !qrsig.isEmpty else {
                self.qrModel.phase = .failed("未获取到 qrsig，请重试")
                return
            }

            guard !Task.isCancelled, self.loginWindow?.isVisible == true else { return }
            self.qrModel.qrImage = image
            self.qrModel.phase = .waiting

            let token = Self.ptqrToken(qrsig)

            // 2. Poll ptqrlogin until scanned/confirmed/expired
            var checkSigURL: URL? = nil
            while !Task.isCancelled, self.loginWindow?.isVisible == true {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, self.loginWindow?.isVisible == true else { return }

                let ms = Int(Date().timeIntervalSince1970 * 1000)
                let pollStr = "https://ssl.ptlogin2.qq.com/ptqrlogin?u1=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump&ptqrtoken=\(token)&ptredirect=0&h=1&t=1&g=1&from_ui=1&ptlang=2052&action=0-0-\(ms)&js_ver=20102616&js_type=1&login_sig=&pt_uistyle=40&aid=716027609&daid=383&pt_3rd_aid=100497308&"
                guard let pollURL = URL(string: pollStr) else { continue }
                var pollReq = URLRequest(url: pollURL, cachePolicy: .reloadIgnoringLocalCacheData)
                pollReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
                pollReq.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")

                guard let (pollData, _) = try? await session.data(for: pollReq),
                      let pollText = String(data: pollData, encoding: .utf8) else { continue }
                let args = Self.parsePtuiCB(pollText)
                guard !args.isEmpty else { continue }

                switch args[0] {
                case "66":
                    if self.qrModel.phase != .waiting { self.qrModel.phase = .waiting }
                case "67":
                    if self.qrModel.phase != .scanned { self.qrModel.phase = .scanned }
                case "65":
                    // Expired -> auto-refresh
                    self.startNativeQRLoginFlow(clearLegacyWebData: false)
                    return
                case "0":
                    if args.count >= 3, let u = URL(string: args[2]) {
                        checkSigURL = u
                    }
                    break
                default:
                    let msg = args.count >= 5 ? args[4] : "登录状态异常"
                    self.qrModel.phase = .failed(msg)
                    return
                }
                if checkSigURL != nil { break }
            }

            guard let sigURL = checkSigURL, !Task.isCancelled else { return }
            self.qrModel.phase = .authorizing

            // 3. Follow check_sig redirect chain to obtain graph.qq.com p_skey
            var sigReq = URLRequest(url: sigURL, cachePolicy: .reloadIgnoringLocalCacheData)
            sigReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            sigReq.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            _ = try? await session.data(for: sigReq)

            let graphCookies = storage.cookies(for: URL(string: "https://graph.qq.com/")!) ?? []
            let pSkey = graphCookies.first(where: { $0.name == "p_skey" && !$0.value.isEmpty })?.value
                ?? storage.cookies?.first(where: { $0.name == "p_skey" && !$0.value.isEmpty })?.value
                ?? ""
            guard !pSkey.isEmpty else {
                self.qrModel.phase = .failed("未获取到授权凭证 p_skey")
                return
            }

            // 4. Exchange p_skey for OAuth2 authorization code (do NOT follow 302 redirect)
            let gtk = Self.extractGtk("p_skey=\(pSkey)")
            let authMs = Int(Date().timeIntervalSince1970 * 1000)
            let formFields: [(String, String)] = [
                ("response_type", "code"),
                ("client_id", "100497308"),
                ("redirect_uri", redirectURI),
                ("scope", "get_user_info,get_app_friends"),
                ("state", "state"),
                ("switch", ""),
                ("from_ptlogin", "1"),
                ("src", "1"),
                ("update_auth", "1"),
                ("openapi", "80901010_1030"),
                ("g_tk", "\(gtk)"),
                ("auth_time", "\(authMs)"),
                ("ui", UUID().uuidString.uppercased())
            ]
            let formBody = formFields.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")

            guard let authURL = URL(string: "https://graph.qq.com/oauth2.0/authorize") else { return }
            var authReq = URLRequest(url: authURL, cachePolicy: .reloadIgnoringLocalCacheData)
            authReq.httpMethod = "POST"
            authReq.httpBody = formBody.data(using: .utf8)
            authReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            authReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            authReq.setValue("https://graph.qq.com/oauth2.0/show", forHTTPHeaderField: "Referer")
            authReq.setValue("https://graph.qq.com", forHTTPHeaderField: "Origin")

            guard let (_, authResp) = try? await noRedir.data(for: authReq),
                  let httpResp = authResp as? HTTPURLResponse,
                  let location = httpResp.value(forHTTPHeaderField: "Location"),
                  let locURL = URL(string: location),
                  let code = URLComponents(url: locURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value,
                  !code.isEmpty else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("OAuth 授权失败，请重试")
                return
            }

            // 5. Call QQ Music's official wx_redirect callback endpoint to issue qm_keyst / qqmusic_key
            let payload: [String: Any] = [
                "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0],
                "req": [
                    "module": "QQConnectLogin.LoginServer",
                    "method": "QQLogin",
                    "param": ["code": code]
                ]
            ]
            guard let musicuURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
                  let body = try? JSONSerialization.data(withJSONObject: payload) else {
                self.qrModel.phase = .failed("登录请求构造失败")
                return
            }
            var loginReq = URLRequest(url: musicuURL, cachePolicy: .reloadIgnoringLocalCacheData)
            loginReq.httpMethod = "POST"
            loginReq.httpBody = body
            loginReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            loginReq.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            loginReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            loginReq.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")

            guard let (loginData, _) = try? await session.data(for: loginReq),
                  let loginJSON = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any],
                  let reqNode = loginJSON["req"] as? [String: Any],
                  (reqNode["code"] as? Int ?? -1) == 0 else {
                guard !Task.isCancelled else { return }
                self.qrModel.phase = .failed("换取音乐票据失败，请重试")
                return
            }

            let reqData = (reqNode["data"] as? [String: Any]) ?? [:]
            guard self.persistAuthFromLoginResponse(loginType: "qq", reqData: reqData, cookies: storage.cookies ?? []) != nil else {
                self.qrModel.phase = .failed("未收到有效音乐登录态")
                return
            }
            self.cleanupLoginUI()
            await self.loadPlaylists()
        }
    }

    // MARK: - Playlists & Search (100% Async URLSession)
    func loadPlaylists() async {
        if !Self.hasAuthCookie(ConfigStore.shared.config.qqCookie) {
            _ = await refreshCookiesFromStore()
        }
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
        if !result.ok, await refreshAuthTokenIfNeeded(force: true) {
            result = await setFavoriteSong(songId: resolvedId, songmid: song.mid, songType: resolvedType, like: shouldLike, cookie: ConfigStore.shared.config.qqCookie)
        } else if !result.ok, let refreshedCookie = await refreshCookiesFromStore(), refreshedCookie != cookie {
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
            Task { await refreshLikedMids(disstid: favId) }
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
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let bodyText = String(data: body, encoding: .utf8) else {
            return (false, "请求构造失败")
        }
        let sign = Self.zzcSign(bodyText)
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musics.fcg?g_tk=\(gtk)&sign=\(sign)") else {
            return (false, "URL 无效")
        }
        guard let data = await fetchData(url: url, method: "POST", body: body, cookie: cookie) else {
            return (false, "网络请求失败")
        }
        let parsedJson: [String: Any]?
        if let utf8Json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parsedJson = utf8Json
        } else {
            let gbkEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            if let gbkStr = String(data: data, encoding: gbkEnc),
               let utf8Data = gbkStr.data(using: .utf8),
               let gbkJson = try? JSONSerialization.jsonObject(with: utf8Data) as? [String: Any] {
                parsedJson = gbkJson
            } else {
                parsedJson = nil
            }
        }
        guard let json = parsedJson else {
            let preview = String(data: data.prefix(40), encoding: .utf8) ?? "\(data.count)B"
            return (false, "响应解析失败: \(preview)")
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
            return (false, "req0.code=\(reqCode)")
        }
        let reqData = req0["data"] as? [String: Any]
        let retCode = reqData?["retCode"] as? Int ?? 0
        if retCode != 0 {
            let msg = (reqData?["message"] as? String) ?? (reqData?["msg"] as? String) ?? ""
            return (false, msg.isEmpty ? "retCode=\(retCode)" : "retCode=\(retCode) \(msg)")
        }
        return (true, nil)
    }

    static func zzcSign(_ payloadText: String) -> String {
        let part1Indexes = [23, 14, 6, 36, 16, 40, 7, 19]
        let part2Indexes = [16, 1, 32, 12, 19, 27, 8, 5]
        let scrambleValues: [UInt8] = [
            89, 39, 179, 150, 218, 82, 58, 252, 177, 52,
            186, 123, 120, 64, 242, 133, 143, 161, 121, 179
        ]
        let digest = Insecure.SHA1.hash(data: Data(payloadText.utf8))
        let digestBytes = Array(digest)
        let sha1Chars = Array(digest.map { String(format: "%02X", $0) }.joined())
        let part1 = part1Indexes.compactMap { $0 < sha1Chars.count ? String(sha1Chars[$0]) : nil }.joined()
        let part2 = part2Indexes.compactMap { $0 < sha1Chars.count ? String(sha1Chars[$0]) : nil }.joined()
        let xored = Data(zip(scrambleValues, digestBytes).map { $0 ^ $1 })
        let b64 = xored.base64EncodedString()
            .replacingOccurrences(of: "+", with: "")
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "=", with: "")
        return ("zzc" + part1 + b64 + part2).lowercased()
    }

    // MARK: - HTTP Helpers
    private func fetchData(url: URL, method: String = "GET", body: Data? = nil, cookie: String? = nil) async -> Data? {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpShouldHandleCookies = false
        req.httpMethod = method
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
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
    static func buildQQCookieHeader(from cookies: [HTTPCookie]) -> String {
        let now = Date()
        var bestByName: [String: (cookie: HTTPCookie, rank: Int)] = [:]
        for ck in cookies {
            let val = ck.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            if let exp = ck.expiresDate, exp < now { continue }
            var dom = ck.domain.lowercased()
            if dom.hasPrefix(".") { dom.removeFirst() }
            let rank: Int
            if dom == "y.qq.com" || dom.hasSuffix(".y.qq.com") {
                rank = 2
            } else if dom == "qq.com" {
                rank = 1
            } else {
                // Exclude ptlogin2.qq.com / xui.ptlogin2.qq.com / graph.qq.com etc.
                continue
            }
            if let existing = bestByName[ck.name] {
                if rank > existing.rank {
                    bestByName[ck.name] = (ck, rank)
                } else if rank == existing.rank {
                    let curExp = ck.expiresDate ?? .distantFuture
                    let oldExp = existing.cookie.expiresDate ?? .distantFuture
                    if curExp > oldExp {
                        bestByName[ck.name] = (ck, rank)
                    }
                }
            } else {
                bestByName[ck.name] = (ck, rank)
            }
        }
        return bestByName.keys.sorted().compactMap { name in
            guard let ck = bestByName[name]?.cookie else { return nil }
            return "\(name)=\(ck.value.trimmingCharacters(in: .whitespacesAndNewlines))"
        }.joined(separator: "; ")
    }

    static func hasAuthCookie(_ cookie: String) -> Bool {
        for part in cookie.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces)
            for prefix in ["qm_keyst=", "qqmusic_key="] where kv.lowercased().hasPrefix(prefix) {
                let val = kv.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { return true }
            }
        }
        return false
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
