import Foundation

/// Manages download and lifecycle of the on-device text cleanup model.
/// Model files live in ~/Library/Application Support/typie/models/cleanup-model/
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
        FileManager.default.fileExists(
            atPath: AppPaths.cleanupModelDir.appendingPathComponent("model.safetensors").path)
    }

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

    // MARK: - Download

    private static let modelBaseURL = "https://github.com/samjhooker/typie/releases/download/v1/"

    private func downloadModel() async throws {
        try FileManager.default.createDirectory(
            at: AppPaths.cleanupModelDir, withIntermediateDirectories: true)

        let files = [
            "config.json", "generation_config.json", "model.safetensors",
            "special_tokens_map.json", "spiece.model", "tokenizer_config.json",
            "tokenizer.json", "added_tokens.json", "formatter.json",
            "normalize.py", "train.py", "train_all.py",
        ]

        for (i, file) in files.enumerated() {
            guard let url = URL(string: Self.modelBaseURL + file) else {
                throw CleanupError.invalidURL(file)
            }
            let progress = Double(i) / Double(files.count)
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.status else { return }
                self.status = .downloading(progress)
            }

            // model.safetensors is ~231MB: stream to disk, don't buffer in RAM.
            if file == "model.safetensors" {
                let (tempURL, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw CleanupError.downloadFailed(file, statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                let dest = AppPaths.cleanupModelDir.appendingPathComponent(file)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tempURL, to: dest)
            } else {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw CleanupError.downloadFailed(file, statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                try data.write(to: AppPaths.cleanupModelDir.appendingPathComponent(file))
            }
        }
    }

    // MARK: - Server

    private func startCleanupServer() async throws {
        guard let (pythonURL, pythonVersion) = await findWorkingPython() else {
            throw CleanupError.pythonMissingDeps
        }
        AppLog.event("cleanup model: using Python \(pythonVersion)")

        // SPM processes Sources/Typie/Resources into typie_Typie.bundle, so
        // the script lands INSIDE that bundle, not at Contents/Resources/.
        let scriptCandidates: [URL] = [
            Bundle.typieResources?.url(forResource: "cleanup_server", withExtension: "py"),
            Bundle.main.resourceURL?.appendingPathComponent("cleanup_server.py"),
            Bundle.main.bundleURL.appendingPathComponent("typie_Typie.bundle/cleanup_server.py"),
        ].compactMap { $0 }
        guard let scriptURL = scriptCandidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw CleanupError.scriptNotFound
        }

        let logFile = AppPaths.cleanupModelDir.appendingPathComponent("cleanup_server.log")
        try? FileManager.default.removeItem(at: logFile)

        let process = Process()
        process.executableURL = pythonURL
        process.arguments = [scriptURL.path]
        process.environment = [
            "MODEL_DIR": AppPaths.cleanupModelDir.path,
            "QUANT": "int8",
            "PORT": "8765",
        ]

        // Capture stdout/stderr to a log file so failures are debuggable.
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let logHandle = try FileHandle(forWritingTo: logFile)
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { try? logHandle.write(contentsOf: data) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { try? logHandle.write(contentsOf: data) }
        }

        try process.run()
        cleanupProcess = process

        // First launch also loads the 231MB model: allow up to 60s.
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 500_000_000)
            if await checkServerReady() {
                AppLog.event("cleanup model: server ready")
                return
            }
            // process died early? surface its log immediately
            if process.isRunning == false {
                let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
                throw CleanupError.serverLaunchFailed(String(log.suffix(400)))
            }
        }
        let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        throw CleanupError.serverStartTimeout(String(log.suffix(400)))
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

    /// Probe candidate Pythons for torch + transformers + quanto.
    private func findWorkingPython() async -> (URL, String)? {
        let candidates = [
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/local/bin/python3"),
            URL(fileURLWithPath: "/usr/bin/python3"),
        ]

        for pythonURL in candidates {
            guard FileManager.default.isExecutableFile(atPath: pythonURL.path) else { continue }

            let proc = Process()
            proc.executableURL = pythonURL
            proc.arguments = [
                "-c",
                "import torch, transformers; from transformers import QuantoConfig; print(torch.__version__)",
            ]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let version = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
                    return (pythonURL, "torch \(version)")
                }
            } catch {
                continue
            }
        }
        return nil
    }

    enum CleanupError: LocalizedError {
        case pythonMissingDeps
        case scriptNotFound
        case serverStartTimeout(String)
        case serverLaunchFailed(String)
        case invalidURL(String)
        case downloadFailed(String, statusCode: Int)

        var errorDescription: String? {
            switch self {
            case .pythonMissingDeps:
                return "Cleanup model needs Python with torch + transformers + quanto. Install with: pip3 install torch transformers optimum-quanto"
            case .scriptNotFound:
                return "Cleanup server script not found in app bundle"
            case .serverStartTimeout(let log):
                return "Cleanup server failed to start. Log:\n\(log)"
            case .serverLaunchFailed(let log):
                return "Cleanup server crashed. Log:\n\(log)"
            case .invalidURL(let file):
                return "Invalid download URL for \(file)"
            case .downloadFailed(let file, let statusCode):
                return "Failed to download \(file) (HTTP \(statusCode))"
            }
        }
    }
}
