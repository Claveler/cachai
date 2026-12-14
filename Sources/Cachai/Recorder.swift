import AVFoundation
import Foundation

/// The microphone. With "keep microphone ready" the audio engine runs all the time (macOS shows its
/// orange mic dot), so a dictation starts instantly even with voice processing, which takes about
/// a second to start. Between dictations nothing is written anywhere: only the last ~0.4 s is held
/// in memory, and it becomes the start of the next recording so the first word isn't clipped.
final class Recorder {
    /// The built audio engine. Present means built; it may be stopped (the mic dot off) between
    /// dictations, and `ensureEngine` restarts it.
    private struct Engine {
        let engine: AVAudioEngine
        /// Device + noise setting it was built with: a change means a rebuild.
        let key: String
        let mono: AVAudioFormat
    }
    private var built: Engine?

    /// One recording, from start to stop.
    private struct Capture {
        let file: AVAudioFile
        let converter: AVAudioConverter
        let url: URL
        let startedAt: Date
    }
    /// What the audio thread does with each buffer: keep the last moment in memory, or write it.
    /// Guarded by `lock` (the audio thread reads it).
    private enum Tap {
        case listening(preroll: [AVAudioPCMBuffer])
        case capturing(Capture)
    }
    private let lock = NSLock()
    private var tap = Tap.listening(preroll: [])
    private let prerollSeconds = 0.4

    var startedAt: Date? {
        lock.withLock { if case .capturing(let c) = tap { c.startedAt } else { nil } }
    }

    /// Called on the audio thread with each mono buffer while recording (for live recognition).
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// Called on the audio thread with a 0...1 loudness value while recording.
    var onLevel: ((Float) -> Void)?

    private static let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true)!

    init() {
        // A new microphone, AirPods connecting, or the system changing the format stops the engine:
        // rebuild it next time (or now, when it should stay ready).
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil,
                                               queue: .main) { [weak self] note in
            guard let self, let e = note.object as? AVAudioEngine, e === self.built?.engine, !self.isRecording else { return }
            self.shutdown()
            let config = Store.loadConfig()
            if config.keepMicReady { try? self.warmUp(config: config) }
        }
    }

    var isRecording: Bool { startedAt != nil }

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    /// Starts the engine (if it isn't already running with these settings) without recording.
    func warmUp(config: Config) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        try ensureEngine(config: config)
    }

    /// Stops the microphone (the orange dot goes away) but keeps the engine built, so the next
    /// start is quicker. Does nothing while recording.
    func release() {
        let stopped: Bool = lock.withLock {
            guard case .listening = tap else { return false }
            tap = .listening(preroll: [])
            return true
        }
        if stopped { built?.engine.stop() }
    }

    /// Stops and discards the engine; the orange mic dot goes away.
    func shutdown() {
        lock.withLock { tap = .listening(preroll: []) }
        if let engine = built?.engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        built = nil
    }

    func start(config: Config = Store.loadConfig()) throws {
        try ensureEngine(config: config)
        guard let mono = built?.mono, let converter = AVAudioConverter(from: mono, to: Self.outFormat) else {
            throw NSError(domain: "Cachai", code: 1, userInfo: [NSLocalizedDescriptionKey: "Audio format not supported"])
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cachai-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: Self.outFormat.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        let capture = Capture(file: file, converter: converter, url: url, startedAt: Date())
        lock.withLock {
            if case .listening(let preroll) = tap {
                for buffer in preroll { Self.write(buffer, to: capture) }   // the moment just before the key press
            }
            tap = .capturing(capture)
        }
    }

    /// Stops recording and returns the WAV file plus how long it recorded.
    func stop() -> (url: URL, seconds: TimeInterval)? {
        let capture: Capture? = lock.withLock {
            guard case .capturing(let c) = tap else { return nil }
            tap = .listening(preroll: [])   // the Capture (and its open WAV file) goes with it
            return c
        }
        guard let capture else { return nil }
        if !Store.loadConfig().keepMicReady { release() }
        return (capture.url, Date().timeIntervalSince(capture.startedAt))
    }

    func cancel() {
        guard let (url, _) = stop() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: engine

    private func ensureEngine(config: Config) throws {
        let key = "\(config.inputDeviceUID)|\(config.reduceNoise)"
        if let engine = built?.engine, built?.key == key {
            if engine.isRunning { return }
            engine.prepare()
            if (try? engine.start()) != nil { return }   // restart the stopped engine (quick path)
        }
        shutdown()
        do {
            built = try build(config: config, key: key)
        } catch where config.reduceNoise {
            // Noise reduction must never stop dictation: fall back to the plain microphone.
            NSLog("Cachai: voice processing failed to start (\(error.localizedDescription)); recording without it")
            shutdown()
            var plain = config
            plain.reduceNoise = false
            built = try build(config: plain, key: key)
        }
    }

    private func build(config: Config, key: String) throws -> Engine {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // A chosen microphone (else the system default).
        if !config.inputDeviceUID.isEmpty, var device = AudioDevices.device(uid: config.inputDeviceUID),
           let unit = input.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        if config.reduceNoise {
            do {
                try input.setVoiceProcessingEnabled(true)
                // Don't turn down the user's music or call audio while dictating.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                NSLog("Cachai: voice processing unavailable: \(error.localizedDescription)")
            }
        }
        // Voice processing hands over several channels; the first is the cleaned-up voice. Use only it.
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1) else {
            throw NSError(domain: "Cachai", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input"])
        }
        let maxPreroll = Int(prerollSeconds * mono.sampleRate)
        input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] raw, _ in
            guard let self, let buffer = Self.firstChannel(of: raw, as: mono) else { return }
            let recording: Bool = self.lock.withLock {
                switch self.tap {
                case .capturing(let capture):
                    Self.write(buffer, to: capture)
                    return true
                case .listening(var preroll):
                    preroll.append(buffer)
                    var frames = preroll.reduce(0) { $0 + Int($1.frameLength) }
                    while frames > maxPreroll, let first = preroll.first {
                        frames -= Int(first.frameLength)
                        preroll.removeFirst()
                    }
                    self.tap = .listening(preroll: preroll)
                    return false
                }
            }
            if recording {
                self.onBuffer?(buffer)
                self.onLevel?(Self.level(of: buffer))
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        return Engine(engine: engine, key: key, mono: mono)
    }

    /// Converts to 16 kHz and appends to the WAV. Called with the lock held.
    private static func write(_ buffer: AVAudioPCMBuffer, to capture: Capture) {
        let converter = capture.converter, file = capture.file
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { try? file.write(from: out) }
    }

    /// Copies channel 0 into a mono float buffer.
    private static func firstChannel(of raw: AVAudioPCMBuffer, as mono: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let src = raw.floatChannelData?[0],
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: raw.frameLength),
              let dst = out.floatChannelData?[0] else { return nil }
        out.frameLength = raw.frameLength
        dst.update(from: src, count: Int(raw.frameLength))
        return out
    }

    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(max((db + 50) / 45, 0), 1)   // about -50 dB silent ... -5 dB loud
    }
}
