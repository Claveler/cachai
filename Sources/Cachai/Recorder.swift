import AVFoundation
import Foundation

/// Captures the microphone with AVAudioEngine. Every buffer goes three ways:
/// to a 16 kHz mono WAV for Whisper, to the live preview, and to the level meter.
final class Recorder {
    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var url: URL?
    private(set) var startedAt: Date?

    /// Called on the audio thread with each raw buffer (for live recognition).
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// Called on the audio thread with a 0...1 loudness value.
    var onLevel: ((Float) -> Void)?

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    func start(config: Config = Store.loadConfig()) throws {
        engine = AVAudioEngine()   // fresh each time: device and voice processing are per engine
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
              let inFormat = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1) else {
            throw NSError(domain: "Cachai", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input"])
        }
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cachai-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: outFormat.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "Cachai", code: 1, userInfo: [NSLocalizedDescriptionKey: "Audio format not supported"])
        }
        self.file = file
        self.converter = converter
        self.url = url

        input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] raw, _ in
            guard let self, let buffer = Self.firstChannel(of: raw, as: inFormat) else { return }
            self.onBuffer?(buffer)
            self.onLevel?(Self.level(of: buffer))
            self.write(buffer, inFormat: inFormat, outFormat: outFormat)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch where config.reduceNoise {
            // Noise reduction must never stop dictation: fall back to the plain microphone.
            NSLog("Cachai: voice processing failed to start (\(error.localizedDescription)); recording without it")
            input.removeTap(onBus: 0)
            var plain = config
            plain.reduceNoise = false
            return try start(config: plain)
        }
        startedAt = Date()
    }

    private func write(_ buffer: AVAudioPCMBuffer, inFormat: AVAudioFormat, outFormat: AVAudioFormat) {
        guard let converter, let file else { return }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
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

    /// Stops and returns the WAV file plus how long it recorded.
    func stop() -> (url: URL, seconds: TimeInterval)? {
        guard let url, let started = startedAt else { return nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil          // closes the WAV
        converter = nil
        self.url = nil
        startedAt = nil
        return (url, Date().timeIntervalSince(started))
    }

    func cancel() {
        guard let (url, _) = stop() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
