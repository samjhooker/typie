import Foundation

/// Manages download and lifecycle of the on-device text cleanup model
/// (T5-small fine-tuned for dictation cleanup: punctuation, paragraph breaks,
/// filler-word removal). Model files live in ~/Library/Application Support/typie/models/cleanup-model/
@MainActor
final class CleanupModelManager {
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

    private var cleanupProcess: Process?

    private init() {}

    static func modelsExist() -> Bool {
        let dir = AppPaths.cleanupModelDir
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path)
    }

    /// Downloads model files from the release server into AppPaths.cleanupModelDir
    /// and starts the local HTTP server on port 8765.
    /// After the first run the app never touches the network again.
    func downloadAndLoad() async throws {
        guard status != .ready else { return }
        status = Self.modelsExist() ? .loading : .downloading(0)
        AppLog.event("cleanup model: \(Self.modelsExist() ? "loading from disk" : "downloading")…")

        do {
            if !Self.modelsExist() {
                try await downloadModel()
            }
            try await startCleanupServer()
            status = .ready
            AppLog.event("cleanup model: ready")
        } catch {
            status = .failed(error.localizedDescription)
            AppLog.event("cleanup model: failed - \(error.localizedDescription)")
        }
    }

    func unload() {
        cleanupProcess?.terminate()
        cleanupProcess = nil
        status = .notDownloaded
    }

    // MARK: - Private

    /// Base URL for model file downloads. Point this at your GitHub release assets
    /// or Hugging Face repo before shipping.
    private static let modelBaseURL = "https://github.com/samjhooker/typie/releases/download/v1/"

    private func downloadModel() async throws {
        let dir = AppPaths.cleanupModelDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let files = [
            "config.json",
            "generation_config.json",
            "model.safetensors",
            "special_tokens_map.json",
            "spiece.model",
            "tokenizer_config.json",
            "tokenizer.json",
            "added_tokens.json",
            "formatter.json",
            "normalize.py",
            "train.py",
            "train_all.py",
        ]

        for i in files.indices {
            let file = files[i]
            guard let url = URL(string: Self.modelBaseURL + file) else {
                throw CleanupError.invalidURL(file)
            }
            let dest = dir.appendingPathComponent(file)
            let progress = Double(i) / Double(files.count)

            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.status else { return }
                self.status = .downloading(progress)
            }

            // model.safetensors is ~231MB: stream to disk via a download
            // task instead of buffering the whole thing in memory.
            if file == "model.safetensors" {
                let (tempURL, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw CleanupError.downloadFailed(file, statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tempURL, to: dest)
            } else {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw CleanupError.downloadFailed(file, statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                try data.write(to: dest)
            }
        }
    }

    private func startCleanupServer() async throws {
        guard let pythonURL = findPython() else {
            throw CleanupError.pythonNotFound
        }

        // The server script is bundled in the app (not downloaded). SPM
        // processes Sources/Typie/Resources into typie_Typie.bundle, so the
        // script lands INSIDE that bundle, not at Contents/Resources/.
        let scriptCandidates: [URL?] = [
            Bundle.typieResources?.url(forResource: "cleanup_server", withExtension: "py"),
            Bundle.main.resourceURL?.appendingPathComponent("cleanup_server.py"),
            Bundle.main.resourceURL?.appendingPathComponent("typie_Typie.bundle/cleanup_server.py"),
        ]
        guard let scriptURL = scriptCandidates.compactMap({ $0 }).first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw CleanupError.scriptNotFound
        }

        let modelDir = AppPaths.cleanupModelDir.path

        let process = Process()
        process.executableURL = pythonURL
        process.arguments = [scriptURL.path]
        // the server reads its config from the environment
        process.environment = [
            "MODEL_DIR": modelDir,
            "QUANT": "int8",
            "PORT": "8765",
        ]

        try process.run()
        cleanupProcess = process

        // Wait for the server: first launch also loads the 231MB model
        // into memory, which takes 10-20s. 60s of polling is plenty.
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 500_000_000) // 0.5s
            if await checkServerReady() {
                return
            }
        }
        throw CleanupError.serverStartTimeout
    }

    private func checkServerReady() async -> Bool {
        guard let url = URL(string: "http://localhost:8765/") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private func findPython() -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/usr/bin/python3"),
            URL(fileURLWithPath: "/usr/local/bin/python3"),
        ]
        for c in candidates {
            if FileManager.default.isExecutableFile(atPath: c.path) {
                return c
            }
        }
        return nil
    }

    enum CleanupError: LocalizedError {
        case pythonNotFound
        case scriptNotFound
        case serverStartTimeout
        case invalidURL(String)
        case downloadFailed(String, statusCode: Int)

        var errorDescription: String? {
            switch self {
            case .pythonNotFound: return "Python 3 not found on this system"
            case .scriptNotFound: return "Cleanup server script not found in app bundle"
            case .serverStartTimeout: return "Cleanup server failed to start"
            case .invalidURL(let file): return "Invalid download URL for \(file)"
            case .downloadFailed(let file, let statusCode): return "Failed to download \(file) (HTTP \(statusCode))"
            }
        }
    }
}
