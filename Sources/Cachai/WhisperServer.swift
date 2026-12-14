import Foundation

/// Keeps Whisper's model loaded between dictations. Running whisper-cli once per dictation reloads
/// the 1.6 GB model from disk every time (1.2 s of a 1.6 s transcription); whisper.cpp's own
/// server, bound to this Mac only, keeps it in memory and answers in about 0.3 s.
/// If the server isn't up, transcription falls back to whisper-cli, so nothing ever waits on it.
final class WhisperServer {
    static let shared = WhisperServer()

    private enum Phase {
        case stopped
        /// Launched, loading the model; `ready` once it answers.
        case starting(Process, port: Int, model: String)
        case ready(Process, port: Int, model: String)
    }

    private let lock = NSLock()
    private var phase = Phase.stopped
    private var pidFile: URL { Store.dir.appendingPathComponent("whisper-server.pid") }

    /// Where to send a recording, if the server is loaded with this model.
    func endpoint(model: String) -> URL? {
        lock.withLock {
            guard case .ready(_, let port, let m) = phase, m == model else { return nil }
            return URL(string: "http://127.0.0.1:\(port)/inference")
        }
    }

    /// Starts the server for this model (or keeps the running one). Safe to call often.
    func start(config: Config) {
        let serverPath = (config.whisperCLI as NSString).deletingLastPathComponent + "/whisper-server"
        guard FileManager.default.isExecutableFile(atPath: serverPath),
              FileManager.default.fileExists(atPath: config.whisperModel) else { return }
        let running: Bool = lock.withLock {
            switch phase {
            case .starting(let p, _, let m), .ready(let p, _, let m): return p.isRunning && m == config.whisperModel
            case .stopped: return false
            }
        }
        if running { return }
        stop()
        killLeftover()
        guard let port = Self.freePort() else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverPath)
        proc.arguments = ["-m", config.whisperModel, "--host", "127.0.0.1", "--port", String(port),
                          "-t", "8", "-nt"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let model = config.whisperModel
        proc.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.lock.withLock {
                switch self.phase {
                case .starting(let q, _, _), .ready(let q, _, _): if q === p { self.phase = .stopped }
                case .stopped: break
                }
            }
        }
        do { try proc.run() } catch { return }
        try? String(proc.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
        lock.withLock { phase = .starting(proc, port: port, model: model) }
        waitUntilReady(proc, port: port, model: model, tries: 60)
    }

    func stop() {
        let proc: Process? = lock.withLock {
            defer { phase = .stopped }
            switch phase {
            case .starting(let p, _, _), .ready(let p, _, _): return p
            case .stopped: return nil
            }
        }
        guard let proc else { return }   // nothing of ours running: keep the file, it may name a leftover
        proc.terminate()
        try? FileManager.default.removeItem(at: pidFile)
    }

    /// Transcribes through the server. Throws if it can't, so the caller can fall back.
    func transcribe(wav: URL, language: Language, hint: String, model: String) throws -> String {
        guard let url = endpoint(model: model) else { throw Failure.notReady }
        let boundary = "cachai-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("language", language.rawValue)
        field("prompt", hint)
        field("response_format", "text")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: wav))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "content-type")
        request.httpBody = body
        let done = DispatchSemaphore(value: 0)
        var result: Result<String, Error> = .failure(Failure.notReady)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let data, (response as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) {
                result = .success(text)
            } else {
                result = .failure(error ?? Failure.badReply)
            }
            done.signal()
        }.resume()
        done.wait()
        return try result.get()
    }

    enum Failure: Error { case notReady, badReply }

    // MARK: -

    private func waitUntilReady(_ proc: Process, port: Int, model: String, tries: Int) {
        guard tries > 0, proc.isRunning, let url = URL(string: "http://127.0.0.1:\(port)/") else { return }
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 2)) { [weak self] _, response, _ in
            guard let self else { return }
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                self.lock.withLock {
                    if case .starting(let p, _, _) = self.phase, p === proc { self.phase = .ready(proc, port: port, model: model) }
                }
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    self.waitUntilReady(proc, port: port, model: model, tries: tries - 1)
                }
            }
        }.resume()
    }

    /// A server left running by an earlier Cachai that didn't quit cleanly.
    private func killLeftover() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        var size = 0
        var name = [CChar](repeating: 0, count: 1024)
        size = Int(proc_name(pid, &name, UInt32(name.count)))
        if size > 0, String(cString: name) == "whisper-server" { kill(pid, SIGTERM) }
        try? FileManager.default.removeItem(at: pidFile)
    }

    /// A port nothing is listening on, chosen by the system.
    private static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        return bound ? Int(UInt16(bigEndian: addr.sin_port)) : nil
    }
}
