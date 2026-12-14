import Foundation

/// Keeps the local cleanup model downloaded. Ollama resumes partial downloads, so whenever the
/// model is missing Cachai asks Ollama to pull it; with no connection it retries every few minutes.
/// This way a download cut off by sleep or a lost Wi-Fi finishes on its own later.
final class ModelDownloader: NSObject, URLSessionDataDelegate {
    static let shared = ModelDownloader()

    enum Status: Equatable {
        case unknown, ready, downloading(done: Int64, total: Int64), waiting(String)
    }

    /// What the downloader is doing. The status shown in Settings is read from it, so it can't say
    /// "waiting" while a download is still running, or "downloading" when nothing is.
    private enum Phase {
        /// Nothing running: not checked yet, or the model is there.
        case idle(ready: Bool)
        /// Asking Ollama which models it has.
        case checking(URLSessionDataTask)
        /// Pulling the model.
        case pulling(Pull)
        /// Ollama off, no connection or an error: trying again in a minute.
        case waiting(String, retry: Timer)
    }
    private struct Pull {
        let task: URLSessionDataTask
        /// Restarts a pull that has made no progress for 3 minutes (Ollama can give up on a dropped
        /// connection without closing the request).
        let watchdog: Timer
        var done: Int64 = 0
        var total: Int64 = 0
        var lastProgress = Date()
        var finished = false
        var error: String?
    }
    private var phase = Phase.idle(ready: false) { didSet { onStatus(status) } }

    var status: Status {
        switch phase {
        case .idle(let ready): ready ? .ready : .unknown
        case .checking: .unknown
        case .pulling(let p): p.finished ? .ready : .downloading(done: p.done, total: p.total)
        case .waiting(let why, _): .waiting(why)
        }
    }
    var onStatus: (Status) -> Void = { _ in }
    private var buffer = Data()
    private var config = Store.loadConfig()
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    /// Check now; pull if missing. Safe to call often.
    func ensure(config: Config) {
        self.config = config
        guard config.cleanupEnabled, config.cleanupProvider != "claude" else { return }
        switch phase {
        case .checking, .pulling: return                 // already on it
        case .waiting(_, let retry): retry.invalidate()  // check now instead of in a minute
        case .idle: break
        }
        guard let url = URL(string: config.ollamaURL + "/api/tags") else { return }
        let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            DispatchQueue.main.async { self?.checked(data: data, error: error, config: config) }
        }
        phase = .checking(task)
        task.resume()
    }

    private func checked(data: Data?, error: Error?, config: Config) {
        guard case .checking = phase else { return }
        if error != nil { return wait("Ollama isn't running") }
        let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["models"]
                     as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        if names.contains(config.ollamaModel) || names.contains(config.ollamaModel + ":latest") {
            phase = .idle(ready: true)
        } else {
            pull()
        }
    }

    private func pull() {
        guard let url = URL(string: config.ollamaURL + "/api/pull") else { return }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": config.ollamaModel, "stream": true])
        buffer = Data()
        let task = session.dataTask(with: request)
        let watchdog = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, case .pulling(let p) = self.phase, p.task === task else { return }
            if Date().timeIntervalSince(p.lastProgress) > 180 { task.cancel() }   // didComplete retries
        }
        phase = .pulling(Pull(task: task, watchdog: watchdog))
        task.resume()
    }

    private func wait(_ why: String) {
        let retry = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            self?.ensure(config: Store.loadConfig())
        }
        phase = .waiting(why, retry: retry)
    }

    // Ollama streams one JSON object per line: {"status":..., "total":..., "completed":...}
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard case .pulling(var p) = phase, p.task === dataTask else { return }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let err = obj["error"] as? String {
                // Ollama reports the error and stops: end this pull, then wait and try again.
                p.error = err
                dataTask.cancel()
                break
            }
            if let total = (obj["total"] as? NSNumber)?.int64Value, total > 100_000_000 {
                let done = (obj["completed"] as? NSNumber)?.int64Value ?? 0
                if done > p.done { p.lastProgress = Date() }
                p.done = done
                p.total = total
            }
            if obj["status"] as? String == "success" { p.finished = true }
        }
        phase = .pulling(p)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard case .pulling(let p) = phase, p.task === task else { return }
        p.watchdog.invalidate()
        if p.finished {
            phase = .idle(ready: true)
            Cleanup.warmUp(config: config)
        } else {
            wait(p.error ?? "No connection, will resume automatically")
        }
    }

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
