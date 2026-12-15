import Foundation

/// Manages download and lifecycle of the on-device text cleanup model.
/// Model files live in ~/Library/Application Support/typie/models/cleanup-model/
/// and are Core ML compiled models (no Python, no extra installs).
@MainActor
final class CleanupModelManager: ObservableObject {
    static let shared = CleanupModelManager()

    enum Status: Equatable {
        case notDownloaded
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var status: Status = .notDownloaded
    var isReady: Bool { if case .ready = status { return true }; return false }

    private var engine: CleanupT5?

    private init() {}

    static func modelsExist() -> Bool {
        ["encoder.mlmodelc", "decoder.mlmodelc", "tokenizer.json"].allSatisfy {
            FileManager.default.fileExists(
                atPath: AppPaths.cleanupModelDir.appendingPathComponent($0).path)
        }
    }

    func downloadAndLoad() async throws {
        guard status != .ready else { return }
        if case .downloading = status { return }
        if case .loading = status { return }
        let exists = Self.modelsExist()
        status = exists ? .loading : .downloading(0)
        AppLog.event("cleanup model: \(exists ? "loading from disk" : "downloading")…")

        do {
            if !exists {
                try await downloadModel()
            }
            if Task.isCancelled {
                status = .notDownloaded
                return
            }
            status = .loading
            let dir = AppPaths.cleanupModelDir
            let loaded = try await Task.detached(priority: .userInitiated) {
                try CleanupT5(modelDir: dir)
            }.value
            engine = loaded
            removeLegacyFiles()
            status = .ready
            AppLog.event("cleanup model: ready")
        } catch {
            engine = nil
            status = .failed(error.localizedDescription)
            AppLog.event("cleanup model: failed - \(error.localizedDescription)")
        }
    }

    func unload() {
        engine = nil
        status = .notDownloaded
    }

    /// Runs the full cleanup (chunking + greedy decode) off the main thread.
    func clean(_ text: String) async -> String? {
        guard let engine else { return nil }
        return await Task.detached(priority: .userInitiated) {
            engine.clean(text)
        }.value
    }

    // MARK: - Download

    private static let modelURL = URL(
        string: "https://github.com/samjhooker/typie/releases/download/v2/typie-cleanup.zip")!

    private func downloadModel() async throws {
        try FileManager.default.createDirectory(
            at: AppPaths.cleanupModelDir, withIntermediateDirectories: true)

        let zipURL = AppPaths.cleanupModelDir.appendingPathComponent("typie-cleanup.zip")
        let downloader = ModelDownloader()
        try await downloader.download(from: Self.modelURL, to: zipURL) { [weak self] fraction in
            Task { @MainActor in
                guard let self, case .downloading = self.status else { return }
                self.status = .downloading(fraction)
            }
        }

        defer { try? FileManager.default.removeItem(at: zipURL) }
        for name in ["encoder.mlmodelc", "decoder.mlmodelc"] {
            let url = AppPaths.cleanupModelDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, AppPaths.cleanupModelDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw CleanupError.unzipFailed
        }

        guard Self.modelsExist() else {
            throw CleanupError.incompleteDownload
        }
    }

    /// v0.3.x shipped a Python model (231MB of safetensors + scripts) that is
    /// never read again. Reclaim the space once the Core ML model is loaded.
    private func removeLegacyFiles() {
        let legacy = [
            "model.safetensors", "config.json", "generation_config.json",
            "special_tokens_map.json", "spiece.model", "tokenizer_config.json",
            "added_tokens.json", "formatter.json", "normalize.py", "train.py",
            "train_all.py", "cleanup_server.log",
        ]
        for name in legacy {
            try? FileManager.default.removeItem(
                at: AppPaths.cleanupModelDir.appendingPathComponent(name))
        }
    }

    enum CleanupError: LocalizedError {
        case incompleteDownload
        case unzipFailed
        case downloadFailed(Int)

        var errorDescription: String? {
            switch self {
            case .incompleteDownload:
                return "the cleanup model download was incomplete — try again."
            case .unzipFailed:
                return "couldn't unpack the cleanup model — try again."
            case .downloadFailed(let code):
                return "couldn't download the cleanup model (HTTP \(code))."
            }
        }
    }
}

private final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var destination: URL?
    private var progress: ((Double) -> Void)?

    func download(
        from url: URL, to destination: URL, progress: @escaping (Double) -> Void
    ) async throws {
        self.destination = destination
        self.progress = progress
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let destination else { return }
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(CleanupModelManager.CleanupError.downloadFailed(http.statusCode))
            return
        }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            finish(nil)
        } catch {
            finish(error)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        if let error { finish(error) }
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        session?.finishTasksAndInvalidate()
        session = nil
        progress = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }
}
