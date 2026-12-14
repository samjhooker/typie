import AppKit
import Foundation
import SwiftUI

enum DictationPhase: Equatable {
    case idle
    case listening
    case transcribing
    case done(ms: Double)
}

/// Owns the dictation state machine and drives the notch UI + history.
@MainActor
final class DictationController: ObservableObject {
    static let shared = DictationController()

    @Published private(set) var phase: DictationPhase = .idle
    @Published private(set) var level: Float = 0
    /// last successful transcript, for the onboarding practice box
    @Published private(set) var lastTranscript: String?
    /// while onboarding, transcripts go to the practice box instead of ⌘V
    var routesToDemoBox = false
    /// last successful transcript, for quick re-paste
    private(set) var lastGoodText: String?

    let modelManager = ModelManager.shared
    private let capture = AudioCapture()
    private let monitor = HotkeyMonitor()
    private var settings: SettingsStore?
    private var phaseResetTask: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?
    private var keyDownAt: Date?

    private init() {}

    func configure(settings: SettingsStore) {
        self.settings = settings

        monitor.onKeyDown = { [weak self] key in
            guard let self, let settings = self.settings else { return }
            AppLog.event("key DOWN \(key.rawValue), bound key: \(settings.hotkey.rawValue), mode: \(settings.triggerMode.rawValue), phase: \(self.phase)")
            guard settings.hotkey == key else { return }
            switch settings.triggerMode {
            case .hold:
                // push-to-talk: down starts, up stops. A down during the
                // post-done cooldown or an in-flight transcribe restarts
                // immediately instead of being swallowed for 1.4s
                guard phase != .listening else { return }
                startFresh()
            case .toggle:
                // one press starts, the next stops; presses during the
                // transcribing/done tail windup into a fresh recording
                switch phase {
                case .listening:
                    stopAndTranscribe()
                default:
                    startFresh()
                }
            case .both:
                // hold OR tap: down starts (or stops a tap-session),
                // a long-enough hold also stops on release
                switch phase {
                case .listening:
                    keyDownAt = nil
                    stopAndTranscribe()
                default:
                    keyDownAt = Date()
                    startFresh()
                }
            }
        }
        monitor.onKeyUp = { [weak self] key in
            guard let self, let settings = self.settings, settings.hotkey == key else { return }
            AppLog.event("key UP \(key.rawValue), phase: \(self.phase)")
            guard phase == .listening else { return }
            switch settings.triggerMode {
            case .hold:
                stopAndTranscribe()
            case .both:
                if let down = keyDownAt, Date().timeIntervalSince(down) >= 0.3 {
                    stopAndTranscribe()
                }
            case .toggle:
                break
            }
        }
    }

    func startMonitoring() {
        let mic = AudioCapture.micPermissionGranted()
        let ax = HotkeyMonitor.accessibilityGranted(prompt: false)
        AppLog.event("startMonitoring, mic: \(mic), accessibility: \(ax), model: \(ModelManager.modelsExist())")
        monitor.start()
    }

    func startRecording() {
        if !ModelManager.modelsExist() {
            AppLog.event("REFUSED to record, model not downloaded yet")
            return
        }
        if !AudioCapture.micPermissionGranted() {
            AppLog.event("REFUSED to record, microphone permission missing")
            return
        }
        do {
            capture.onLevel = { [weak self] value in
                MainActor.assumeIsolated {
                    self?.level = value
                }
            }
            try capture.start()
            phase = .listening
            if settings?.cleanupMode == "apple" {
                DictationCleanup.prewarm()
            }
            SoundPlayer.playPress()
            AppLog.event("recording started")
        } catch {
            AppLog.event("ERROR starting recording: \(error)")
        }
    }

    func stopAndTranscribe() {
        guard phase == .listening else { return }
        let samples = capture.stop()
        phase = .transcribing
        SoundPlayer.playRelease()
        AppLog.event("recording stopped, \(samples.count) samples, \(String(format: "%.1f", Double(samples.count) / 16_000))s")
        transcribeTask = Task { [weak self] in
            await self?.transcribe(samples: samples)
        }
    }

    /// Abort any leftover transcribe/cooldown state and start listening.
    /// Lets stop → immediately-start feel instant instead of waiting out
    /// the 1.4s idle reset. An in-flight transcription is cancelled WITHOUT
    /// pasting its (now unwanted) text.
    private func startFresh() {
        transcribeTask?.cancel()
        transcribeTask = nil
        phaseResetTask?.cancel()
        phaseResetTask = nil
        startRecording()
    }

    private func transcribe(samples: [Float]) async {
        if Task.isCancelled { return }
        guard !samples.isEmpty else {
            finishWithFailure()
            return
        }
        // the model chokes on ultra-short clips (invalidAudioData)
        let seconds = Double(samples.count) / 16_000
        guard seconds >= 0.5 else {
            AppLog.event(String(format: "clip too short (%.1fs), skipping model", seconds))
            finishWithFailure()
            return
        }
        do {
            let (text, ms) = try await modelManager.transcribe(samples)
            // a fresh recording started while this was running: drop the
            // result entirely, no paste, no phase changes
            guard !Task.isCancelled else {
                AppLog.event("dictation: superseded by a new recording, discarding transcript")
                return
            }
            if text.isEmpty {
                finishWithFailure()
                return
            }
            AppLog.event("transcribed in \(Int(ms))ms: \"\(text)\"")
            var finalText = text
            var totalMs = ms
            let cleanupMode = settings?.cleanupMode ?? "none"
            if cleanupMode != "none",
               text.split(separator: " ").count >= 4 {
                let cleanupStarted = Date()
                var cleaned: String?
                if cleanupMode == "local", CleanupModelManager.shared.isReady {
                    cleaned = await callCleanupServer(text)
                }
                if cleaned == nil {
                    // apple mode, or local model unavailable/failed: Apple Intelligence fallback
                    cleaned = await DictationCleanup.clean(text)
                }
                totalMs += Date().timeIntervalSince(cleanupStarted) * 1_000
                // a fresh recording started while the model was working:
                // drop this whole result, cleaned or not
                if Task.isCancelled { return }
                if let cleaned {
                    finalText = cleaned
                    AppLog.event("cleaned up: \"\(cleaned)\"")
                }
            }
            lastGoodText = finalText
            if routesToDemoBox {
                AppLog.event("routing transcript to onboarding practice box (paste skipped)")
                lastTranscript = finalText
            } else {
                TextInserter.paste(finalText)
            }
            StatsStore.shared.record(text: finalText, latencyMs: totalMs, audioSeconds: seconds)
            if let settings {
                HistoryStore.shared.add(
                    text: finalText,
                    rawText: finalText == text ? nil : text,
                    latencyMs: totalMs,
                    enabled: settings.historyEnabled,
                    samples: samples
                )
            }
            phase = .done(ms: Double(Int(totalMs.rounded())))
            scheduleIdleReset()
        } catch {
            // cancelled because a new recording superseded this pass — stay
            // quiet, the new session owns the phase now
            if Task.isCancelled { return }
            AppLog.event("ERROR transcription failed: \(error)")
            finishWithFailure()
        }
    }

    private func callCleanupServer(_ text: String) async -> String? {
        guard let url = URL(string: "http://localhost:8765/format") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try? JSONSerialization.data(withJSONObject: ["text": text])
        request.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return result?["result"] as? String
        } catch {
            return nil
        }
    }

    private func finishWithFailure() {
        // No text came back; show a brief "hmm" then go idle.
        phase = .done(ms: -1)
        scheduleIdleReset()
    }

    private func scheduleIdleReset(after delay: TimeInterval = 1.4) {
        phaseResetTask?.cancel()
        phaseResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if !Task.isCancelled {
                self?.phase = .idle
            }
        }
    }
}
