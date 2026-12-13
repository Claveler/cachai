import Foundation

/// Keeps the local cleanup model downloaded. Ollama resumes partial downloads, so whenever the
/// model is missing Cachai asks Ollama to pull it; with no connection it retries every few minutes.
/// This way a download cut off by sleep or a lost Wi-Fi finishes on its own later.
final class ModelDownloader: NSObject, URLSessionDataDelegate {
    static let shared = ModelDownloader()

    enum Status: Equatable {
        case unknown, ready, downloading(done: Int64, total: Int64), waiting(String)
    }

    private(set) var status: Status = .unknown { didSet { notify() } }
    var onStatus: (Status) -> Void = { _ in }
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var retry: Timer?
    /// Restarts a download that has made no progress for 3 minutes (Ollama can give up on a
    /// dropped connection without closing the request).
    private var watchdog: Timer?
    private var lastProgress = Date()
    private var lastDone: Int64 = 0
    private var config = Store.loadConfig()
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    /// Check now; pull if missing. Safe to call often.
    func ensure(config: Config) {
        self.config = config
        guard config.cleanupEnabled, config.cleanupProvider != "claude" else { return }
        guard task == nil else { return }
        guard let url = URL(string: config.ollamaURL + "/api/tags") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error != nil {
                    self.status = .waiting("Ollama isn't running")
                    self.scheduleRetry()
                    return
                }
                let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["models"]
                             as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
                if names.contains(config.ollamaModel) || names.contains(config.ollamaModel + ":latest") {
                    self.status = .ready
                } else {
                    self.pull()
                }
            }
        }.resume()
    }

    private func pull() {
        guard task == nil, let url = URL(string: config.ollamaURL + "/api/pull") else { return }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": config.ollamaModel, "stream": true])
        buffer = Data()
        status = .downloading(done: 0, total: 0)
        lastProgress = Date()
        lastDone = 0
        task = session.dataTask(with: request)
        task?.resume()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.task != nil else { return }
            if Date().timeIntervalSince(self.lastProgress) > 180 {
                self.task?.cancel()   // didComplete runs and schedules a retry
            }
        }
    }

    // Ollama streams one JSON object per line: {"status":..., "total":..., "completed":...}
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let err = obj["error"] as? String {
                status = .waiting(err)
                continue
            }
            if let total = (obj["total"] as? NSNumber)?.int64Value, total > 100_000_000 {
                let done = (obj["completed"] as? NSNumber)?.int64Value ?? 0
                if done > lastDone { lastDone = done; lastProgress = Date() }
                status = .downloading(done: done, total: total)
            }
            if obj["status"] as? String == "success" { status = .ready }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        self.task = nil
        watchdog?.invalidate()
        if status == .ready {
            retry?.invalidate()
            Cleanup.warmUp(config: config)
        } else {
            if error != nil { status = .waiting("No connection, will resume automatically") }
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.ensure(config: Store.loadConfig())
        }
    }

    private func notify() { onStatus(status) }

    var label: String {
        switch status {
        case .unknown: return ""
        case .ready: return "Model ready"
        case .downloading(let done, let total):
            guard total > 0 else { return "Starting download…" }
            let gb = { (b: Int64) in String(format: "%.1f", Double(b) / 1e9) }
            return "Downloading \(gb(done)) of \(gb(total)) GB (\(Int(Double(done) / Double(total) * 100))%)"
        case .waiting(let why): return why
        }
    }
}
