import Foundation
import ServiceManagement
import SwiftUI

enum HotkeyKey: String, CaseIterable, Codable {
    case rightOption = "Right ⌥ Option"
    case rightCommand = "Right ⌘ Command"
    case rightControl = "Right ⌃ Control"
    case leftOption = "Left ⌥ Option"
    case leftCommand = "Left ⌘ Command"
    case leftControl = "Left ⌃ Control"

    var keyCode: Int {
        switch self {
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightControl: return 62
        case .leftOption: return 58
        case .leftCommand: return 55
        case .leftControl: return 59
        }
    }

    var mask: CGEventFlags {
        switch self {
        case .rightOption, .leftOption: return .maskAlternate
        case .rightCommand, .leftCommand: return .maskCommand
        case .rightControl, .leftControl: return .maskControl
        }
    }

    var shortLabel: String {
        switch self {
        case .rightOption, .leftOption: return "⌥"
        case .rightCommand, .leftCommand: return "⌘"
        case .rightControl, .leftControl: return "⌃"
        }
    }

    static func fromKeyCode(_ code: Int) -> HotkeyKey? {
        allCases.first { $0.keyCode == code }
    }
}

/// How the hotkey behaves. Both = hold works AND tap works.
enum TriggerMode: String, CaseIterable, Codable {
    case both = "Hold or tap"
    case hold = "Hold to talk"
    case toggle = "Tap to toggle"

    var icon: String {
        switch self {
        case .both: return "sparkles"
        case .hold: return "hand.raised.fill"
        case .toggle: return "hand.tap.fill"
        }
    }

    var hint: String {
        switch self {
        case .both: return "hold it and speak, or tap to start and tap again to stop"
        case .hold: return "hold the key while you speak, let go to transcribe"
        case .toggle: return "press once to start, press again to stop"
        }
    }
}

final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private let defaults: UserDefaults

    @Published var hotkey: HotkeyKey {
        didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") }
    }
    @Published var triggerMode: TriggerMode {
        didSet { defaults.set(triggerMode.rawValue, forKey: "triggerMode") }
    }
    @Published var historyEnabled: Bool {
        didSet { defaults.set(historyEnabled, forKey: "historyEnabled") }
    }
    @Published var launchAtLogin: Bool {
        didSet { applyLaunchAtLogin(launchAtLogin) }
    }
    @Published var onboardingDone: Bool {
        didSet { defaults.set(onboardingDone, forKey: "onboardingDone") }
    }
    /// voice notes keep their raw audio for replay (PRD F2, default off)
    @Published var notesKeepAudio: Bool {
        didSet { defaults.set(notesKeepAudio, forKey: "notesKeepAudio") }
    }
    /// meeting capture mixes the user's mic into the system-audio track (F4)
    /// default ON, a meeting transcript should contain BOTH sides of the
    /// call (system audio = everyone else, mic = you), not just one
    @Published var meetingMixMic: Bool {
        didSet { defaults.set(meetingMixMic, forKey: "meetingMixMic") }
    }
    /// transcribes + meetings keep their audio so transcripts are scrubbable
    /// word-by-word (default ON, replay is the whole point of a transcript)
    @Published var transcriptsKeepAudio: Bool {
        didSet { defaults.set(transcriptsKeepAudio, forKey: "transcriptsKeepAudio") }
    }
    /// Apple Intelligence features (AI summaries, breakdowns, fix-with-AI).
    /// Default ON — it's on-device, free, and only runs when the OS offers
    /// it; the toggle just lets people opt out of the wait times.
    @Published var aiEnabled: Bool {
        didSet { defaults.set(aiEnabled, forKey: "aiEnabled") }
    }
    /// Clean each dictation through the on-device model before pasting:
    /// filler words out, punctuation and paragraph breaks in. Default ON.
    @Published var dictationCleanupEnabled: Bool {
        didSet { defaults.set(dictationCleanupEnabled, forKey: "dictationCleanupEnabled") }
    }
    /// Use the local T5 cleanup model (downloads ~80MB on first use). Default OFF.
    @Published var cleanupModelEnabled: Bool {
        didSet {
            defaults.set(cleanupModelEnabled, forKey: "cleanupModelEnabled")
            updateCleanupModel()
        }
    }
    /// Cleanup mode: none, apple, or local. Source of truth for dictation cleanup.
    @Published var cleanupMode: String {
        didSet {
            defaults.set(cleanupMode, forKey: "cleanupMode")
            // keep legacy flags in sync for onboarding / older call sites;
            // cleanupModelEnabled's observer handles loading/unloading
            dictationCleanupEnabled = (cleanupMode != "none")
            cleanupModelEnabled = (cleanupMode == "local")
        }
    }
    /// "system" (follows macOS) | "light" | "dark", webui + window chrome
    @Published var appearance: String {
        didSet {
            defaults.set(appearance, forKey: "appearance")
            Self.applyAppearance(appearance)
        }
    }

    /// NSApp.appearance nil = follow the system (default)
    static func applyAppearance(_ pref: String) {
        switch pref {
        case "dark": NSApp?.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp?.appearance = NSAppearance(named: .aqua)
        default: NSApp?.appearance = nil
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hotkey = HotkeyKey(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .rightOption
        triggerMode = TriggerMode(rawValue: defaults.string(forKey: "triggerMode") ?? "") ?? .both
        historyEnabled = defaults.object(forKey: "historyEnabled") as? Bool ?? true
        launchAtLogin = defaults.object(forKey: "launchAtLogin") as? Bool ?? true
        onboardingDone = defaults.bool(forKey: "onboardingDone")
        // default ON, user explicitly asked for audio to be saved
        notesKeepAudio = defaults.object(forKey: "notesKeepAudio") as? Bool ?? true
        // default ON, both sides of every call, out of the box
        meetingMixMic = defaults.object(forKey: "meetingMixMic") as? Bool ?? true
        transcriptsKeepAudio = defaults.object(forKey: "transcriptsKeepAudio") as? Bool ?? true
        aiEnabled = defaults.object(forKey: "aiEnabled") as? Bool ?? true
        let wasCleanup = defaults.object(forKey: "dictationCleanupEnabled") as? Bool ?? true
        let wasLocal = defaults.object(forKey: "cleanupModelEnabled") as? Bool ?? false
        // migrate: derive mode from legacy flags on first run under the new setting
        let mode: String
        if let stored = defaults.string(forKey: "cleanupMode") {
            mode = stored
        } else if wasLocal {
            mode = "local"
        } else if wasCleanup {
            mode = "apple"
        } else {
            mode = "none"
        }
        // first assignments don't fire didSet, so the app delegate starts the
        // model once instead of the migration also kicking off a load here
        dictationCleanupEnabled = (mode != "none")
        cleanupModelEnabled = (mode == "local")
        cleanupMode = mode
        appearance = defaults.string(forKey: "appearance") ?? "system"
        Self.applyAppearance(appearance)
    }

    private var cleanupModelTask: Task<Void, Never>?

    private func updateCleanupModel() {
        cleanupModelTask?.cancel()
        cleanupModelTask = Task { [weak self] in
            guard let self else { return }
            do {
                if self.cleanupModelEnabled {
                    try await CleanupModelManager.shared.downloadAndLoad()
                } else {
                    await CleanupModelManager.shared.unload()
                }
            } catch {
                AppLog.event("cleanup model: failed - \(error.localizedDescription)")
            }
        }
    }

    /// Starts the local cleanup model at launch when it's the selected mode.
    func loadCleanupModelIfNeeded() {
        if cleanupMode == "local" { updateCleanupModel() }
    }

    /// Applies the current launch-at-login preference to the system.
    /// Called once at app start since init assignments don't fire didSet.
    func syncLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            let service = SMAppService.mainApp
            if launchAtLogin && service.status != .enabled {
                try service.register()
            } else if !launchAtLogin && service.status == .enabled {
                try service.unregister()
            }
        } catch {
            NSLog("typie: launch at login sync failed: \(error)")
        }
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        defaults.set(enabled, forKey: "launchAtLogin")
        guard #available(macOS 13.0, *) else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("typie: launch at login failed: \(error)")
        }
    }
}
