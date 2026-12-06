import Foundation
import CoreAudio
import Accelerate
import QuartzCore

struct AudioSnapshot {
    var bands: [Float] = [Float](repeating: 0, count: 64)
    var bass: Float = 0
    var mid: Float = 0
    var treble: Float = 0
    var beat: Float = 0
    var beatTriggered: Bool = false
    var activeFade: Float = 0
}

/// Zero-overhead in-process CoreAudio Process Tap + Accelerate vDSP 64-band FFT engine.
/// Directly feeds Metal shaders & native visualizer layers with 0ms IPC latency.
final class AudioTapEngine: ObservableObject {
    static let shared = AudioTapEngine()

    @Published private(set) var statusText: String = "正在连接系统音频…"

    private let fftSize = 1024
    private let halfFFT = 512
    private let bandCount = 64

    private var ringBuffer: [Float]
    private var writeIndex = 0
    private let ringLock = NSLock()

    private let window: [Float]
    private let fftSetup: vDSP_DFT_Setup?
    private let bandEdges: [Int]
    private var smoothed: [Float]

    private var bassAvg: Float = 0.08
    private var beatPulse: Float = 0
    private var lastBeatAt: CFTimeInterval = 0
    private var lastAudioAt: CFTimeInterval = 0
    private var activeFade: Float = 0

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "com.auraeq.native.audio.io", qos: .userInteractive)
    private var isRunning = false

    private init() {
        self.ringBuffer = [Float](repeating: 0, count: 1024)
        self.smoothed = [Float](repeating: 0, count: 64)

        var win = [Float](repeating: 0, count: 1024)
        vDSP_hann_window(&win, vDSP_Length(1024), Int32(vDSP_HANN_NORM))
        self.window = win
        self.fftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(1024), .FORWARD)

        var edges = [Int]()
        edges.reserveCapacity(65)
        for i in 0...64 {
            let t = Double(i) / 64.0
            let bin = Int(round(1.0 * pow(Double(511) / 1.0, t)))
            edges.append(max(1, min(511, bin)))
        }
        self.bandEdges = edges
    }

    func start() {
        guard !isRunning else { return }
        guard #available(macOS 14.2, *) else {
            DispatchQueue.main.async { self.statusText = "需要 macOS 14.2+" }
            return
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "AuraEQ Native Tap"
        tapDesc.muteBehavior = .unmuted

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let status = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard status == noErr else {
            DispatchQueue.main.async { self.statusText = "请在系统设置允许「录屏与系统录音」" }
            return
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AuraEQNativeAgg",
            kAudioAggregateDeviceUIDKey: "com.auraeq.native.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr else {
            AudioHardwareDestroyProcessTap(newTapID)
            DispatchQueue.main.async { self.statusText = "音频设备初始化失败" }
            return
        }

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, newAggID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            guard let self = self else { return }
            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let first = bufferList.first, let mData = first.mData else { return }
            let channels = max(1, Int(first.mNumberChannels))
            let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = floatCount / channels
            let floatPtr = mData.assumingMemoryBound(to: Float.self)
            self.pushSamples(floatPtr, count: frameCount, stride: channels)
        }

        guard procStatus == noErr, let validProcID = procID else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        guard AudioDeviceStart(newAggID, validProcID) == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, validProcID)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        self.tapID = newTapID
        self.aggDeviceID = newAggID
        self.ioProcID = validProcID
        self.isRunning = true
        DispatchQueue.main.async { self.statusText = "系统音频已连接" }
    }

    func stop() {
        guard isRunning else { return }
        if let proc = ioProcID {
            AudioDeviceStop(aggDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggDeviceID, proc)
            ioProcID = nil
        }
        if aggDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggDeviceID)
            aggDeviceID = kAudioObjectUnknown
        }
        if #available(macOS 14.2, *), tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        isRunning = false
        DispatchQueue.main.async { self.statusText = "已暂停渲染" }
    }

    private func pushSamples(_ ptr: UnsafePointer<Float>, count: Int, stride: Int) {
        ringLock.lock()
        var idx = writeIndex
        var i = 0
        while i < count {
            ringBuffer[idx] = ptr[i * stride]
            idx = (idx + 1) & 1023
            i += 1
        }
        writeIndex = idx
        ringLock.unlock()
    }

    /// Called once per display frame (~60-120fps) to compute fresh FFT bands + beat onset.
    func sampleFrame(sensitivity: Float, dt: Float) -> AudioSnapshot {
        var samples = [Float](repeating: 0, count: fftSize)
        ringLock.lock()
        let idx = writeIndex
        let tail = fftSize - idx
        for i in 0..<tail { samples[i] = ringBuffer[idx + i] }
        for i in 0..<idx { samples[tail + i] = ringBuffer[i] }
        ringLock.unlock()

        var snap = AudioSnapshot()
        guard let setup = fftSetup else { return snap }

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

        let normFactor: Float = 1.0 / Float(fftSize)
        var maxEnergy: Float = 0
        var bassSum: Float = 0
        var midSum: Float = 0
        var trebleSum: Float = 0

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
            let rawNorm = max(0.0, min(1.0, (db + 68.0 + trebleBoost) / 48.0))
            let target = min(1.0, rawNorm * sensitivity)

            let prev = smoothed[b]
            let next = target > prev ? prev * 0.22 + target * 0.78 : prev * 0.76 + target * 0.24
            smoothed[b] = next
            snap.bands[b] = next
            if next > maxEnergy { maxEnergy = next }

            if b < 11 { bassSum += next }
            else if b < 38 { midSum += next }
            else { trebleSum += next }
        }

        let now = CACurrentMediaTime()
        if maxEnergy > 0.025 {
            lastAudioAt = now
        }

        let targetFade: Float = (now - lastAudioAt < 1.8) ? 1.0 : 0.0
        let fadeRate: Float = targetFade > activeFade ? 10.0 : 1.6
        activeFade += (targetFade - activeFade) * min(1.0, dt * fadeRate)

        let bass = bassSum / 11.0
        let mid = midSum / 27.0
        let treble = trebleSum / 26.0

        bassAvg = bassAvg * 0.92 + bass * 0.08
        var triggered = false
        if bass > 0.24 && bass > bassAvg * 1.30 && (now - lastBeatAt) > 0.21 {
            lastBeatAt = now
            beatPulse = 1.0
            triggered = true
        } else {
            beatPulse = max(0, beatPulse - dt * 3.8)
        }

        snap.bass = bass * activeFade
        snap.mid = mid * activeFade
        snap.treble = treble * activeFade
        snap.beat = beatPulse * activeFade
        snap.beatTriggered = triggered
        snap.activeFade = activeFade
        return snap
    }
}
