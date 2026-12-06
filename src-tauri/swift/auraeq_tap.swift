import Foundation
import CoreAudio
import Accelerate
import AppKit
import ApplicationServices

// AuraEQ macOS Native Helper:
// 1. CoreAudio Process Tap + vDSP 64-band FFT -> stdout "EQ:v0,...,v63" (~60Hz)
// 2. QQMusic & NetEase Cloud Music live lyric reader via macOS Accessibility -> stdout "LYRIC:{json}"

let fftSize = 1024
let halfFFT = fftSize / 2
let bandCount = 64

let outputLock = NSLock()
func emitLine(_ line: String) {
    outputLock.lock()
    print(line)
    fflush(stdout)
    outputLock.unlock()
}

// MARK: - Accessibility Lyric Reader (QQMusic & NetEase Cloud Music)
final class LyricReader {
    private let targetBundles: [(bundle: String, name: String)] = [
        ("com.tencent.QQMusicMac", "QQ音乐"),
        ("com.netease.163music", "网易云音乐"),
    ]

    private var lastText = ""
    private var lastStatus = ""

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var val: AnyObject?
        if AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success {
            if let s = val as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private func isIgnoredLabel(_ text: String) -> Bool {
        let lower = text.lowercased()
        if text.count <= 1 { return true }
        let blocked = [
            "qq音乐", "qqmusic", "网易云音乐", "neteasemusic",
            "roundcornerwindow", "window", "panel", "menu",
            "菜单栏歌词", "桌面歌词", "播放", "暂停", "上一首", "下一首",
            "关闭", "最小化", "最大化", "词", "喜欢", "设置",
        ]
        if blocked.contains(lower) { return true }
        if text.range(of: #"^\d{1,2}:\d{2}(\s*/\s*\d{1,2}:\d{2})?$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private func collectTexts(_ el: AXUIElement, depth: Int, out: inout [String]) {
        if depth > 6 || out.count >= 8 { return }
        let role = axString(el, kAXRoleAttribute) ?? ""
        // Never treat AXWindow container titles (e.g. "RoundCornerWindow") as lyrics
        if role != "AXWindow" {
            for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                if let s = axString(el, attr), !isIgnoredLabel(s) {
                    if !out.contains(s) { out.append(s) }
                }
            }
        }
        var children: AnyObject?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
           let arr = children as? [AXUIElement] {
            for c in arr.prefix(25) {
                collectTexts(c, depth: depth + 1, out: &out)
            }
        }
    }

    private func readFromApp(_ app: NSRunningApplication) -> String? {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)

        // 1. Prefer AXExtrasMenuBar (macOS Menu Bar Lyrics in QQMusic / NetEase)
        var extras: AnyObject?
        if AXUIElementCopyAttributeValue(axApp, "AXExtrasMenuBar" as CFString, &extras) == .success,
           let mb = extras {
            var texts: [String] = []
            collectTexts(mb as! AXUIElement, depth: 0, out: &texts)
            if let best = texts.max(by: { $0.count < $1.count }) {
                return best
            }
        }

        // 2. Fallback: check small floating desktop lyric windows
        var wins: AnyObject?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &wins) == .success,
           let wArr = wins as? [AXUIElement] {
            for w in wArr {
                var sizeVal: AnyObject?
                var isCompact = false
                if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeVal) == .success,
                   let axVal = sizeVal {
                    var sz = CGSize.zero
                    if AXValueGetValue(axVal as! AXValue, .cgSize, &sz) {
                        // Desktop lyric bars are typically wide and short (height < 220pt)
                        isCompact = sz.height > 20 && sz.height < 220 && sz.width > 180
                    }
                }
                if isCompact {
                    var texts: [String] = []
                    collectTexts(w, depth: 0, out: &texts)
                    if let best = texts.max(by: { $0.count < $1.count }) {
                        return best
                    }
                }
            }
        }

        return nil
    }

    func poll() {
        if !AXIsProcessTrusted() {
            emitStatus("no_ax")
            return
        }

        let running = NSWorkspace.shared.runningApplications
        var foundTargetApp = false

        for target in targetBundles {
            if let app = running.first(where: { $0.bundleIdentifier == target.bundle }) {
                foundTargetApp = true
                if let lyric = readFromApp(app) {
                    emitStatus("active:\(target.name)")
                    if lyric != lastText {
                        lastText = lyric
                        emitLyric(text: lyric, source: target.name)
                    }
                    return
                }
            }
        }

        if foundTargetApp {
            emitStatus("waiting")
        } else {
            emitStatus("idle")
        }
        if !lastText.isEmpty {
            lastText = ""
            emitLyric(text: "", source: "")
        }
    }

    private func emitStatus(_ status: String) {
        if status != lastStatus {
            lastStatus = status
            emitLine("LYRIC_STATUS:\(status)")
        }
    }

    private func emitLyric(text: String, source: String) {
        let payload: [String: Any] = ["text": text, "source": source]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            emitLine("LYRIC:\(json)")
        }
    }
}

// MARK: - CoreAudio FFT Processor
final class SpectrumProcessor {
    private var ringBuffer = [Float](repeating: 0, count: fftSize)
    private var writeIndex = 0
    private let lock = NSLock()

    private let window: [Float]
    private let fftSetup: vDSP_DFT_Setup?
    private var smoothed = [Float](repeating: 0, count: bandCount)
    private let bandEdges: [Int]

    init() {
        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.window = win
        self.fftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD)

        var edges = [Int]()
        edges.reserveCapacity(bandCount + 1)
        let minBin: Double = 1.0
        let maxBin: Double = Double(halfFFT - 1)
        for i in 0...bandCount {
            let t = Double(i) / Double(bandCount)
            let bin = Int(round(minBin * pow(maxBin / minBin, t)))
            edges.append(max(1, min(halfFFT - 1, bin)))
        }
        self.bandEdges = edges
    }

    func pushSamples(_ ptr: UnsafePointer<Float>, count: Int, stride: Int) {
        lock.lock()
        defer { lock.unlock() }
        var i = 0
        while i < count {
            ringBuffer[writeIndex] = ptr[i * stride]
            writeIndex = (writeIndex + 1) % fftSize
            i += 1
        }
    }

    func computeBands() -> [UInt8] {
        var samples = [Float](repeating: 0, count: fftSize)
        lock.lock()
        let idx = writeIndex
        let tailCount = fftSize - idx
        for i in 0..<tailCount {
            samples[i] = ringBuffer[idx + i]
        }
        for i in 0..<idx {
            samples[tailCount + i] = ringBuffer[i]
        }
        lock.unlock()

        guard let setup = fftSetup else {
            return [UInt8](repeating: 0, count: bandCount)
        }

        var windowed = [Float](repeating: 0, count: fftSize)
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))

        let zeros = [Float](repeating: 0, count: fftSize)
        var outReal = [Float](repeating: 0, count: fftSize)
        var outImag = [Float](repeating: 0, count: fftSize)

        vDSP_DFT_Execute(setup, windowed, zeros, &outReal, &outImag)

        var mags = [Float](repeating: 0, count: halfFFT)
        outReal.withUnsafeMutableBufferPointer { rPtr in
            outImag.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(halfFFT))
            }
        }

        var result = [UInt8](repeating: 0, count: bandCount)
        let normFactor: Float = 1.0 / Float(fftSize)

        for b in 0..<bandCount {
            let start = bandEdges[b]
            let end = max(start + 1, bandEdges[b + 1])
            var peak: Float = 0
            for k in start..<min(end, halfFFT) {
                let m = mags[k] * normFactor
                if m > peak { peak = m }
            }
            let db = 20.0 * log10(max(peak, 1e-6))
            let trebleBoost = Float(b) / Float(bandCount) * 11.0
            let normalized = max(0.0, min(1.0, (db + 68.0 + trebleBoost) / 48.0))

            let prev = smoothed[b]
            let next = normalized > prev
                ? prev * 0.14 + normalized * 0.86
                : prev * 0.62 + normalized * 0.38
            smoothed[b] = next
            result[b] = UInt8(max(0, min(255, Int(next * 255.0))))
        }

        return result
    }
}

func runHelper() {
    // Start 4Hz QQMusic / NetEase lyric reader
    let lyricReader = LyricReader()
    let lyricTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    lyricTimer.schedule(deadline: .now() + 0.3, repeating: .milliseconds(250))
    lyricTimer.setEventHandler {
        lyricReader.poll()
    }
    lyricTimer.resume()

    guard #available(macOS 14.2, *) else {
        fputs("macOS 14.2+ required for CoreAudio Process Tap\n", stderr)
        dispatchMain()
    }

    let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    tapDesc.name = "AuraEQ System Tap"
    tapDesc.muteBehavior = .unmuted

    var tapID: AudioObjectID = kAudioObjectUnknown
    let status = AudioHardwareCreateProcessTap(tapDesc, &tapID)
    guard status == noErr else {
        fputs("AudioHardwareCreateProcessTap failed (status \(status)).\n", stderr)
        dispatchMain()
    }

    let tapUID = tapDesc.uuid.uuidString
    let aggDesc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "AuraEQTapAggregate",
        kAudioAggregateDeviceUIDKey: "com.auraeq.tap.\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceTapListKey: [
            [
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true
            ]
        ]
    ]

    var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggDeviceID)
    guard aggStatus == noErr else {
        AudioHardwareDestroyProcessTap(tapID)
        fputs("AudioHardwareCreateAggregateDevice failed (status \(aggStatus))\n", stderr)
        dispatchMain()
    }

    let processor = SpectrumProcessor()
    var ioProcID: AudioDeviceIOProcID?
    let ioQueue = DispatchQueue(label: "com.auraeq.tap.io", qos: .userInteractive)

    let procStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggDeviceID, ioQueue) { _, inInputData, _, _, _ in
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let first = bufferList.first, let mData = first.mData else { return }
        let channels = max(1, Int(first.mNumberChannels))
        let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = floatCount / channels
        let floatPtr = mData.assumingMemoryBound(to: Float.self)
        processor.pushSamples(floatPtr, count: frameCount, stride: channels)
    }

    guard procStatus == noErr, let validProcID = ioProcID else {
        AudioHardwareDestroyAggregateDevice(aggDeviceID)
        AudioHardwareDestroyProcessTap(tapID)
        fputs("AudioDeviceCreateIOProcIDWithBlock failed (status \(procStatus))\n", stderr)
        dispatchMain()
    }

    let startStatus = AudioDeviceStart(aggDeviceID, validProcID)
    guard startStatus == noErr else {
        AudioDeviceDestroyIOProcID(aggDeviceID, validProcID)
        AudioHardwareDestroyAggregateDevice(aggDeviceID)
        AudioHardwareDestroyProcessTap(tapID)
        fputs("AudioDeviceStart failed (status \(startStatus))\n", stderr)
        dispatchMain()
    }

    emitLine("STATUS:active")

    let eqTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
    eqTimer.schedule(deadline: .now(), repeating: .milliseconds(16))
    eqTimer.setEventHandler {
        let bands = processor.computeBands()
        emitLine("EQ:" + bands.map { String($0) }.joined(separator: ","))
    }
    eqTimer.resume()

    signal(SIGTERM) { _ in exit(0) }
    signal(SIGINT) { _ in exit(0) }

    dispatchMain()
}

runHelper()
