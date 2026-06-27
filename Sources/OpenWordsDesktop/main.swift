import AppKit
import AVFoundation
import OpenWordsRuntime
import SwiftUI

private enum DesktopVersion {
    static let current = "0.1.0"
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlURL: URL
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }
}

private struct GitHubAsset: Decodable {
    let name: String
    let browserDownloadURL: URL

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

private enum Paths {
    static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("OpenWords", isDirectory: true)
    }

    static var configDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/openwords", isDirectory: true)
    }

    static var configFile: URL {
        configDirectory.appendingPathComponent("openwords.env")
    }

    static var replacementsFile: URL {
        configDirectory.appendingPathComponent("replacements.tsv")
    }

    static var statsFile: URL {
        appSupport.appendingPathComponent("stats.json")
    }

    static var lastTranscriptFile: URL {
        appSupport.appendingPathComponent("last-transcript.txt")
    }

    static var pidFile: URL {
        appSupport.appendingPathComponent("desktop-listener.pid")
    }

    static var listenerLogFile: URL {
        appSupport.appendingPathComponent("logs/desktop-listener.log")
    }

    static var setupMarker: URL {
        appSupport.appendingPathComponent("setup-complete")
    }

    static var launchAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/app.openwords.OpenWords.plist")
    }
}

private struct ModelPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let power: String
    let minimumMemoryGB: UInt64
}

private let modelPresets = [
    ModelPreset(id: "parakeet-v3", title: "Parakeet v3", subtitle: "Best default for Apple Silicon", power: "Balanced", minimumMemoryGB: 8),
    ModelPreset(id: "parakeet-v2", title: "Parakeet v2", subtitle: "English-only recall option", power: "Balanced", minimumMemoryGB: 8),
    ModelPreset(id: "parakeet-110m", title: "Parakeet 110M", subtitle: "Lower memory and battery use", power: "Saver", minimumMemoryGB: 0),
    ModelPreset(id: "apple-speech", title: "Apple Speech", subtitle: "macOS 26+ on-device option", power: "Saver", minimumMemoryGB: 0),
    ModelPreset(id: "whisper-large-v3", title: "Whisper Large v3", subtitle: "Heavier fallback", power: "High", minimumMemoryGB: 24),
    ModelPreset(id: "whisper-large-v3-turbo", title: "Whisper Large v3 Turbo", subtitle: "Faster Whisper fallback", power: "High", minimumMemoryGB: 24)
]

private let languageOptions: [(code: String, name: String)] = [
    ("en", "English"),
    ("en-IN", "English (India)"),
    ("es", "Spanish"),
    ("fr", "French"),
    ("de", "German"),
    ("it", "Italian"),
    ("pt", "Portuguese"),
    ("nl", "Dutch"),
    ("pl", "Polish"),
    ("cs", "Czech"),
    ("ro", "Romanian"),
    ("ru", "Russian"),
    ("hi", "Hindi"),
    ("ja", "Japanese"),
    ("zh", "Chinese")
]

private struct UsageStats: Codable {
    var dictations: Int
    var totalWords: Int
    var totalCharacters: Int
    var lastWords: Int
    var lastCharacters: Int
    var updatedAt: String
}

@MainActor
private final class OpenWordsController: ObservableObject {
    @Published var selectedPreset = "parakeet-v3"
    @Published var language = "en"
    @Published var isRunning = false
    @Published var status = "Ready"
    @Published var updateStatus = "Checking for updates..."
    @Published var latestReleaseURL: URL?
    @Published var latestDMGURL: URL?
    @Published var recommendation = "parakeet-v3"
    @Published var opensAtLogin = false
    @Published var batteryAutoSaver = true
    @Published var batterySaverThreshold = 20
    @Published var batteryStatusText = "Power: unknown"
    @Published var batterySaverActive = false
    @Published var saveDebugAudio = false
    @Published var logTranscripts = false
    @Published var hasLastTranscript = false
    @Published var runningFromDiskImage = false
    @Published var installLocationText = "Checking install location..."
    @Published var accessibilityTrusted = false
    @Published var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var stats = UsageStats(dictations: 0, totalWords: 0, totalCharacters: 0, lastWords: 0, lastCharacters: 0, updatedAt: "")

    var memoryGB: UInt64 {
        ProcessInfo.processInfo.physicalMemory / 1_073_741_824
    }

    private var cachedBatteryInfo: (onBattery: Bool, percent: Int?) = (false, nil)
    private var batteryInfoUpdatedAt = Date.distantPast

    init() {
        ensureConfig()
        loadConfig()
        refresh()
        checkForUpdates()
    }

    func refresh() {
        isRunning = runningPID() != nil || OpenWordsListener.isRunning()
        recommendation = recommendedPreset()
        opensAtLogin = FileManager.default.fileExists(atPath: Paths.launchAgent.path)
        accessibilityTrusted = AXIsProcessTrusted()
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        updateInstallLocationState()
        loadStats()
        hasLastTranscript = FileManager.default.fileExists(atPath: Paths.lastTranscriptFile.path)
        updateBatteryState()
        status = isRunning ? runningStatusText : "Stopped"
    }

    func requestAccessibilityAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        accessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        openAccessibilitySettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.refresh()
        }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor in
                self.refresh()
            }
        }
    }

    func openAccessibilitySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    func resetAccessibilityPermission() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", "app.openwords.OpenWords"]

        do {
            try process.run()
            process.waitUntilExit()
            status = process.terminationStatus == 0
                ? "Accessibility reset. Request it again for this app copy."
                : "Accessibility reset failed."
        } catch {
            status = "Accessibility reset failed: \(error.localizedDescription)"
        }

        refresh()
        openAccessibilitySettings()
    }

    func openInputMonitoringSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    func openMicrophoneSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    func setOpenAtLogin(_ enabled: Bool) {
        if enabled {
            enableOpenAtLogin()
        } else {
            try? FileManager.default.removeItem(at: Paths.launchAgent)
        }
        refresh()
    }

    func applyRecommendation() {
        selectedPreset = recommendation
        saveConfig()
    }

    func saveConfig() {
        guard isSupported(selectedPreset) else {
            status = "\(selectedPreset) needs more memory. Choose a lighter model."
            return
        }

        ensureConfig()
        var lines = [
            "OPENWORDS_MODEL_PRESET=\(selectedPreset)",
            "OPENWORDS_LANGUAGE=\(language)",
            "OPENWORDS_BACKEND=\(backend(for: selectedPreset))",
            "OPENWORDS_POWER_MODE=\(powerMode(for: selectedPreset))",
            "OPENWORDS_BATTERY_AUTO_SAVER=\(batteryAutoSaver ? "1" : "0")",
            "OPENWORDS_BATTERY_SAVER_THRESHOLD=\(batterySaverThreshold)",
            "OPENWORDS_SAVE_DEBUG_AUDIO=\(saveDebugAudio ? "1" : "0")",
            "OPENWORDS_LOG_TRANSCRIPTS=\(logTranscripts ? "1" : "0")",
            "OPENWORDS_REPLACEMENTS_FILE=\(Paths.replacementsFile.path)"
        ]

        switch selectedPreset {
        case "parakeet-v2":
            lines.append("OPENWORDS_PARAKEET_VERSION=v2")
        case "parakeet-110m":
            lines.append("OPENWORDS_PARAKEET_VERSION=110m")
        case "whisper-large-v3":
            lines.append("OPENWORDS_MODEL=large-v3-v20240930_626MB")
        case "whisper-large-v3-turbo":
            lines.append("OPENWORDS_MODEL=large-v3-v20240930_turbo_632MB")
        default:
            lines.append("OPENWORDS_PARAKEET_VERSION=v3")
        }

        try? lines.joined(separator: "\n").appending("\n").write(to: Paths.configFile, atomically: true, encoding: .utf8)
        status = "Saved. Restart listener to apply."
    }

    func start() {
        saveConfig()
        guard accessibilityTrusted else {
            status = "Approve Accessibility, then reopen OpenWords."
            requestAccessibilityAccess()
            return
        }
        guard runningPID() == nil && !OpenWordsListener.isRunning() else {
            refresh()
            return
        }

        // Export config variables to the current process's environment.
        // This ensures the in-process Configuration.load() will pick them up.
        let environment = listenerEnvironment()
        for (key, value) in environment {
            setenv(key, value, 1)
        }

        OpenWordsListener.start()
        status = runningStatusText
        refresh()
    }

    func checkForUpdates() {
        updateStatus = "Checking for updates..."
        let url = URL(string: "https://api.github.com/repos/siddvoh/openwords/releases/latest")!
        URLSession.shared.dataTask(with: url) { data, _, error in
            Task { @MainActor in
                if let error {
                    self.updateStatus = "Update check failed: \(error.localizedDescription)"
                    return
                }

                guard let data,
                      let release = try? JSONDecoder().decode(GitHubRelease.self, from: data)
                else {
                    self.updateStatus = "No release information available"
                    return
                }

                self.latestReleaseURL = release.htmlURL
                self.latestDMGURL = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }?.browserDownloadURL
                if self.isNewer(release.tagName, than: DesktopVersion.current) {
                    self.updateStatus = "Update available: \(release.tagName)"
                } else {
                    self.updateStatus = "OpenWords is up to date"
                }
            }
        }.resume()
    }

    func openLatestRelease() {
        let url = latestReleaseURL ?? URL(string: "https://github.com/siddvoh/openwords/releases")!
        NSWorkspace.shared.open(url)
    }

    func pasteLastTranscript() {
        guard let transcript = try? String(contentsOf: Paths.lastTranscriptFile).trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty
        else {
            status = "No saved transcript yet."
            hasLastTranscript = false
            return
        }

        guard accessibilityTrusted else {
            status = "Approve Accessibility before pasting."
            requestAccessibilityAccess()
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcript, forType: .string)

        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
        status = "Pasted last transcript."
    }

    func copyLastTranscript() {
        guard let transcript = try? String(contentsOf: Paths.lastTranscriptFile).trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty
        else {
            status = "No saved transcript yet."
            hasLastTranscript = false
            return
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)
        status = "Copied last transcript."
    }

    func openReplacementsFile() {
        ensureReplacementsFile()
        NSWorkspace.shared.open(Paths.replacementsFile)
    }

    func downloadLatestDMG() {
        guard let latestDMGURL else {
            openLatestRelease()
            return
        }

        updateStatus = "Downloading update..."
        URLSession.shared.downloadTask(with: latestDMGURL) { temporaryURL, _, error in
            Task { @MainActor in
                if let error {
                    self.updateStatus = "Download failed: \(error.localizedDescription)"
                    return
                }

                guard let temporaryURL else {
                    self.updateStatus = "Download failed"
                    return
                }

                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser
                let destination = downloads.appendingPathComponent(latestDMGURL.lastPathComponent)
                try? FileManager.default.removeItem(at: destination)

                do {
                    try FileManager.default.moveItem(at: temporaryURL, to: destination)
                    self.updateStatus = "Downloaded \(destination.lastPathComponent)"
                    NSWorkspace.shared.open(destination)
                } catch {
                    self.updateStatus = "Could not save update: \(error.localizedDescription)"
                }
            }
        }.resume()
    }

    func stop() {
        if let pid = runningPID() {
            kill(pid, SIGTERM)
            try? FileManager.default.removeItem(at: Paths.pidFile)
        }
        OpenWordsListener.stop()
        refresh()
    }

    private func ensureConfig() {
        try? FileManager.default.createDirectory(at: Paths.configDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: Paths.configFile.path) {
            saveConfig()
        }
    }

    private func loadConfig() {
        guard let text = try? String(contentsOf: Paths.configFile) else {
            return
        }
        let config = parseEnv(text)
        selectedPreset = config["OPENWORDS_MODEL_PRESET"] ?? selectedPreset
        language = config["OPENWORDS_LANGUAGE"] ?? language
        batteryAutoSaver = parseBool(config["OPENWORDS_BATTERY_AUTO_SAVER"], defaultValue: true)
        batterySaverThreshold = Int(config["OPENWORDS_BATTERY_SAVER_THRESHOLD"] ?? "") ?? batterySaverThreshold
        saveDebugAudio = parseBool(config["OPENWORDS_SAVE_DEBUG_AUDIO"], defaultValue: false)
        logTranscripts = parseBool(config["OPENWORDS_LOG_TRANSCRIPTS"], defaultValue: false)
    }

    private func loadStats() {
        guard let data = try? Data(contentsOf: Paths.statsFile),
              let decoded = try? JSONDecoder().decode(UsageStats.self, from: data)
        else {
            return
        }
        stats = decoded
    }

    private func listenerEnvironment() -> [String: String] {
        ensureReplacementsFile()
        var environment = ProcessInfo.processInfo.environment
        if let text = try? String(contentsOf: Paths.configFile) {
            for (key, value) in parseEnv(text) {
                environment[key] = value
            }
        }
        if shouldUseBatterySaver() {
            environment["OPENWORDS_BACKEND"] = "parakeet"
            environment["OPENWORDS_MODEL_PRESET"] = "parakeet-110m"
            environment["OPENWORDS_PARAKEET_VERSION"] = "110m"
            environment["OPENWORDS_POWER_MODE"] = "saver"
        }
        return environment
    }

    private func ensureReplacementsFile() {
        try? FileManager.default.createDirectory(at: Paths.configDirectory, withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: Paths.replacementsFile.path) else {
            return
        }

        let template = """
        # OpenWords vocabulary and replacements.
        # Use one correction per line as source<TAB>target or source=target.
        # Examples:
        # para heat\tParakeet
        # open words=OpenWords

        """
        try? template.write(to: Paths.replacementsFile, atomically: true, encoding: .utf8)
    }

    private var runningStatusText: String {
        batterySaverActive ? "Listening for Fn with battery saver" : "Listening for Fn"
    }

    private func parseEnv(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("#"),
                  let separator = line.firstIndex(of: "=")
            else {
                continue
            }
            let key = String(line[..<separator])
            let value = String(line[line.index(after: separator)...])
            result[key] = value
        }
        return result
    }

    private func runningPID() -> pid_t? {
        guard let text = try? String(contentsOf: Paths.pidFile),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0
        else {
            return nil
        }
        return pid
    }

    private func recommendedPreset() -> String {
        if memoryGB <= 8 {
            return "parakeet-110m"
        }
        let battery = batteryInfo()
        if battery.onBattery, let percent = battery.percent, percent < batterySaverThreshold {
            return "parakeet-110m"
        }
        return "parakeet-v3"
    }

    private func updateInstallLocationState() {
        let bundlePath = Bundle.main.bundlePath
        runningFromDiskImage = bundlePath.hasPrefix("/Volumes/")
        if runningFromDiskImage {
            installLocationText = "Running from the DMG. Drag OpenWords to Applications before granting permissions."
            return
        }
        if bundlePath.hasPrefix("/Applications/") {
            installLocationText = "Installed in Applications."
            return
        }
        installLocationText = "Running from \(bundlePath). Permissions may not transfer to another copy."
    }

    private func shouldUseBatterySaver() -> Bool {
        guard batteryAutoSaver else { return false }
        let battery = batteryInfo(force: true)
        guard battery.onBattery, let percent = battery.percent else { return false }
        return percent < batterySaverThreshold
    }

    private func updateBatteryState() {
        let battery = batteryInfo()
        batterySaverActive = batteryAutoSaver && battery.onBattery && (battery.percent ?? 100) < batterySaverThreshold

        if battery.onBattery {
            batteryStatusText = "Battery: \(battery.percent.map { "\($0)%" } ?? "unknown")"
        } else {
            batteryStatusText = "Power: AC or unknown"
        }
    }

    private func batteryInfo(force: Bool = false) -> (onBattery: Bool, percent: Int?) {
        if let onBatteryOverride = ProcessInfo.processInfo.environment["OPENWORDS_ON_BATTERY_OVERRIDE"] {
            let percentOverride = ProcessInfo.processInfo.environment["OPENWORDS_BATTERY_PERCENT_OVERRIDE"].flatMap(Int.init)
            return (onBatteryOverride == "1", percentOverride)
        }

        if !force && Date().timeIntervalSince(batteryInfoUpdatedAt) < 30 {
            return cachedBatteryInfo
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "batt"]
        process.standardOutput = pipe
        process.standardError = nil

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            cachedBatteryInfo = (false, nil)
            batteryInfoUpdatedAt = Date()
            return cachedBatteryInfo
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        cachedBatteryInfo = (text.contains("Battery Power"), parseBatteryPercent(from: text))
        batteryInfoUpdatedAt = Date()
        return cachedBatteryInfo
    }

    private func parseBatteryPercent(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)%"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let matchRange = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return Int(String(text[matchRange]))
    }

    private func parseBool(_ value: String?, defaultValue: Bool) -> Bool {
        guard let value else { return defaultValue }
        switch value.lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return defaultValue
        }
    }

    func isSupported(_ presetID: String) -> Bool {
        guard let preset = modelPresets.first(where: { $0.id == presetID }) else {
            return false
        }
        return memoryGB >= preset.minimumMemoryGB
    }

    func availabilityText(for preset: ModelPreset) -> String {
        if isSupported(preset.id) {
            return "Available"
        }
        return "Needs \(preset.minimumMemoryGB)GB RAM"
    }

    private func isNewer(_ tag: String, than current: String) -> Bool {
        let latest = versionComponents(tag)
        let currentComponents = versionComponents(current)
        for index in 0..<max(latest.count, currentComponents.count) {
            let left = index < latest.count ? latest[index] : 0
            let right = index < currentComponents.count ? currentComponents[index] : 0
            if left > right { return true }
            if left < right { return false }
        }
        return false
    }

    private func versionComponents(_ version: String) -> [Int] {
        version
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(separator: ".")
            .map { Int($0.filter(\.isNumber)) ?? 0 }
    }

    private func backend(for preset: String) -> String {
        if preset.hasPrefix("whisper") {
            return "whisperkit"
        }
        if preset == "apple-speech" {
            return "apple"
        }
        return "parakeet"
    }

    private func powerMode(for preset: String) -> String {
        if preset == "parakeet-110m" || preset == "apple-speech" {
            return "saver"
        }
        if preset.hasPrefix("whisper") {
            return "high"
        }
        return "balanced"
    }

    private func openSettings(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    private func enableOpenAtLogin() {
        let appPath = Bundle.main.bundlePath
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>app.openwords.OpenWords</string>
          <key>ProgramArguments</key>
          <array>
            <string>/usr/bin/open</string>
            <string>\(appPath)</string>
          </array>
          <key>RunAtLoad</key>
          <true/>
        </dict>
        </plist>
        """
        try? FileManager.default.createDirectory(at: Paths.launchAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? plist.write(to: Paths.launchAgent, atomically: true, encoding: .utf8)
    }
}

private enum AppSection: String, CaseIterable, Identifiable {
    case dictation = "Dictation"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .dictation: return "mic.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

private struct ContentView: View {
    @StateObject private var controller = OpenWordsController()
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("setupComplete") private var setupComplete = FileManager.default.fileExists(atPath: Paths.setupMarker.path)
    @Environment(\.colorScheme) private var systemScheme
    @State private var selectedSection: AppSection = .dictation

    var body: some View {
        HStack(spacing: 0) {
            sidebar

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 32) {
                    header
                    mainContent
                }
                .padding(.horizontal, 44)
                .padding(.top, 40)
                .padding(.bottom, 42)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 860, height: 640)
        .background(appBackground)
        .foregroundStyle(primaryText)
        .controlSize(.large)
        .preferredColorScheme(preferredScheme)
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            controller.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openWordsCheckForUpdates)) { _ in
            controller.checkForUpdates()
        }
        .sheet(isPresented: .constant(!setupComplete)) {
            SetupWizard(controller: controller, setupComplete: $setupComplete)
                .preferredColorScheme(preferredScheme)
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch selectedSection {
        case .dictation:
            dictationHomeView
        case .settings:
            settingsView
        }
    }

    private var dictationHomeView: some View {
        VStack(alignment: .leading, spacing: 24) {
            dictationPreview

            HStack(spacing: 16) {
                metricTile("Words", "\(controller.stats.totalWords)", "total dictated")
                metricTile("Dictations", "\(controller.stats.dictations)", "sessions")
                metricTile("Last", "\(controller.stats.lastWords)", "words")
            }

            HStack {
                statusPill
                Spacer()
                Button("Copy Last") {
                    controller.copyLastTranscript()
                }
                .disabled(!controller.hasLastTranscript)
                Button("Paste Last") {
                    controller.pasteLastTranscript()
                }
                .disabled(!controller.hasLastTranscript)
                Button(controller.isRunning ? "Stop Listener" : "Start Listener") {
                    controller.isRunning ? controller.stop() : controller.start()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            }
        }
    }

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 24) {
            settingsPanel {
                settingRow("Model", detail: modelDetailText) {
                    Picker("Model", selection: $controller.selectedPreset) {
                        ForEach(modelPresets) { preset in
                            Text(preset.title)
                                .tag(preset.id)
                                .disabled(!controller.isSupported(preset.id))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }

                settingRow("Language", detail: "English (India) and English variants use English decoding.") {
                    Picker("Language", selection: $controller.language) {
                        ForEach(languageOptions, id: \.code) { option in
                            Text(option.name).tag(option.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }

                settingRow("Low battery mode", detail: batterySaverDetailText) {
                    Toggle("", isOn: $controller.batteryAutoSaver)
                        .labelsHidden()
                }

                settingRow("Threshold", detail: "Switch at listener startup below \(controller.batterySaverThreshold)%.") {
                    Stepper("\(controller.batterySaverThreshold)%", value: $controller.batterySaverThreshold, in: 5...80, step: 5)
                        .frame(width: 118)
                }

                settingRow("Appearance", detail: "Use system appearance, light, or dark.") {
                    Picker("Appearance", selection: $appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                settingRow("Updates", detail: controller.updateStatus) {
                    HStack(spacing: 8) {
                        Button("Check") { controller.checkForUpdates() }
                        Button("Download") { controller.downloadLatestDMG() }
                    }
                }

                settingRow("Vocabulary", detail: "Correct names, brands, and phrases before paste.") {
                    Button("Edit") {
                        controller.openReplacementsFile()
                    }
                }

                settingRow("Install location", detail: controller.installLocationText) {
                    Text(controller.runningFromDiskImage ? "DMG" : "OK")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(controller.runningFromDiskImage ? accent : .secondary)
                }

                settingRow("Microphone", detail: microphoneText) {
                    Button(controller.microphoneStatus == .notDetermined ? "Allow" : "Settings") {
                        if controller.microphoneStatus == .notDetermined {
                            controller.requestMicrophone()
                        } else {
                            controller.openMicrophoneSettings()
                        }
                    }
                }

                settingRow("Accessibility", detail: accessibilityDetailText) {
                    HStack(spacing: 8) {
                        Button(controller.accessibilityTrusted ? "Settings" : "Request") {
                            controller.accessibilityTrusted ? controller.openAccessibilitySettings() : controller.requestAccessibilityAccess()
                        }
                        Button("Reset") {
                            controller.resetAccessibilityPermission()
                        }
                        Button("Refresh") {
                            controller.refresh()
                        }
                    }
                }

                settingRow("Input Monitoring", detail: "Approve if macOS asks for Fn key monitoring. Reopen OpenWords after changing it.") {
                    Button("Settings") {
                        controller.openInputMonitoringSettings()
                    }
                }

                settingRow("Open at login", detail: controller.opensAtLogin ? "OpenWords starts when you sign in." : "OpenWords stays off until you open it.") {
                    Toggle("", isOn: Binding(
                        get: { controller.opensAtLogin },
                        set: { controller.setOpenAtLogin($0) }
                    ))
                    .labelsHidden()
                }

                settingRow("Save debug audio", detail: controller.saveDebugAudio ? "Keeps last-recording.wav for local debugging." : "Off. Recordings are deleted after transcription.") {
                    Toggle("", isOn: $controller.saveDebugAudio)
                        .labelsHidden()
                }

                settingRow("Transcript logs", detail: controller.logTranscripts ? "Logs transcript text locally." : "Off. Logs only character counts.") {
                    Toggle("", isOn: $controller.logTranscripts)
                        .labelsHidden()
                }
            }

            HStack {
                Button("Save Settings") { controller.saveConfig() }
                Spacer()
                Button("Check for Updates") {
                    controller.checkForUpdates()
                }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: 12) {
                AppIconView()
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenWords")
                        .font(.system(size: 17, weight: .semibold))
                    Text(controller.isRunning ? "Listening" : "Ready")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 36)

            VStack(spacing: 8) {
                ForEach(AppSection.allCases) { section in
                    sidebarButton(section)
                }
            }

            Spacer()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(controller.isRunning ? Color.green : Color.secondary.opacity(0.55))
                        .frame(width: 8, height: 8)
                    Text(controller.status)
                        .lineLimit(1)
                }
                Text(controller.batteryStatusText)
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(glassFill.opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
        .frame(width: 196)
        .background(
            LinearGradient(
                colors: isLightAppearance
                    ? [Color.white.opacity(0.44), Color.white.opacity(0.22)]
                    : [Color.white.opacity(0.055), Color.white.opacity(0.025)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func sidebarButton(_ section: AppSection) -> some View {
        Button {
            selectedSection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selectedSection == section ? accent : .secondary)
                    .frame(width: 18)
                Text(section.rawValue)
                    .font(.system(size: 13, weight: selectedSection == section ? .semibold : .regular))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background {
                if selectedSection == section {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.regularMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(accent.opacity(0.22), lineWidth: 1)
                        )
                        .shadow(color: accent.opacity(isLightAppearance ? 0.09 : 0.16), radius: 16, y: 7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.14), value: selectedSection)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 7) {
                Text("OpenWords")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                Text(headerTitle)
                    .font(.system(size: 36, weight: .semibold))
                Text(headerSubtitle)
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                controller.isRunning ? controller.stop() : controller.start()
            } label: {
                Label(controller.isRunning ? "Stop" : "Start", systemImage: controller.isRunning ? "stop.fill" : "play.fill")
                    .frame(width: 86)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .controlSize(.large)
        }
    }

    private var dictationPreview: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 7) {
                    Circle().fill(Color.red.opacity(0.75)).frame(width: 9, height: 9)
                    Circle().fill(Color.yellow.opacity(0.75)).frame(width: 9, height: 9)
                    Circle().fill(Color.green.opacity(0.75)).frame(width: 9, height: 9)
                    Text("Notes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 6)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Hold Fn, speak, release.")
                        .font(.system(size: 21, weight: .semibold))
                    Text("OpenWords listens locally, cleans the phrase, and pastes it into the app you were already using.")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineSpacing(5)
                }
                .padding(.bottom, 36)
            }
            .padding(30)
            .frame(maxWidth: .infinity, minHeight: 238, alignment: .topLeading)
            .background(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .stroke(Color.white.opacity(isLightAppearance ? 0.50 : 0.10), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            listeningPill
                .padding(.trailing, 34)
                .padding(.bottom, 32)
        }
    }

    private var listeningPill: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(controller.isRunning ? accent : Color.secondary.opacity(0.45))
                .frame(width: 11, height: 11)
                .shadow(color: accent.opacity(controller.isRunning ? 0.35 : 0), radius: 8)
            waveform
            Text(controller.isRunning ? "Listening" : "Idle")
                .font(.system(size: 13, weight: .medium))
            Text("fn")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .shadow(color: Color.black.opacity(isLightAppearance ? 0.08 : 0.22), radius: 18, y: 8)
    }

    private var statusPill: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(controller.isRunning ? Color.green : Color.secondary.opacity(0.55))
                .frame(width: 9, height: 9)
            Text(controller.status)
                .font(.system(size: 13, weight: .medium))
            Text(controller.batteryStatusText)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
    }

    private var waveform: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<18, id: \.self) { index in
                Capsule()
                    .fill(accent.opacity(controller.isRunning ? 0.72 : 0.22))
                    .frame(width: 2, height: controller.isRunning ? CGFloat(5 + ((index * 7) % 16)) : 3)
            }
        }
        .frame(width: 68, height: 22)
    }

    private func settingsPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(.regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(isLightAppearance ? 0.50 : 0.10), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: Color.black.opacity(isLightAppearance ? 0.06 : 0.22), radius: 24, y: 12)
    }

    private func settingRow<Trailing: View>(_ title: String, detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.secondary.opacity(0.14))
                .frame(height: 1)
                .padding(.leading, 24)
        }
    }

    private func metricTile(_ title: String, _ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value)
                .font(.system(size: 28, weight: .semibold, design: .rounded))
            Text(title)
                .font(.system(size: 13, weight: .medium))
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: Color.black.opacity(isLightAppearance ? 0.05 : 0.18), radius: 18, y: 10)
    }

    private var headerTitle: String {
        switch selectedSection {
        case .dictation: return "Speak into anything."
        case .settings: return "Settings, quietly."
        }
    }

    private var headerSubtitle: String {
        switch selectedSection {
        case .dictation: return "Hold Fn, dictate naturally, and OpenWords pastes the cleaned text back where you were."
        case .settings: return "Model, language, permissions, startup, updates, and power behavior live here."
        }
    }

    private var preferredScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    private var isLightAppearance: Bool {
        appearance == "light" || (appearance == "system" && systemScheme == .light)
    }

    private var appBackground: some View {
        ZStack {
            Color(nsColor: isLightAppearance ? .windowBackgroundColor : .black)
            LinearGradient(
                colors: isLightAppearance
                    ? [
                        Color(red: 0.98, green: 0.97, blue: 0.95),
                        Color(red: 0.94, green: 0.97, blue: 0.98),
                        Color(red: 0.97, green: 0.95, blue: 0.99)
                    ]
                    : [
                        Color(red: 0.075, green: 0.082, blue: 0.088),
                        Color(red: 0.105, green: 0.104, blue: 0.118),
                        Color(red: 0.075, green: 0.095, blue: 0.108)
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }

    private var primaryText: Color {
        isLightAppearance ? Color(red: 0.10, green: 0.10, blue: 0.11) : Color.white.opacity(0.94)
    }

    private var accent: Color {
        Color(red: 0.98, green: 0.28, blue: 0.24)
    }

    private var glassFill: Color {
        isLightAppearance ? Color.white.opacity(0.48) : Color.white.opacity(0.08)
    }

    private var activePresetTitle: String {
        modelPresets.first(where: { $0.id == controller.selectedPreset })?.title ?? controller.selectedPreset
    }

    private var modelDetailText: String {
        guard let preset = modelPresets.first(where: { $0.id == controller.selectedPreset }) else {
            return ""
        }
        if controller.isSupported(preset.id) {
            return "\(preset.subtitle). This Mac has \(controller.memoryGB)GB RAM."
        }
        return "\(preset.subtitle). Requires \(preset.minimumMemoryGB)GB RAM; this Mac has \(controller.memoryGB)GB."
    }

    private var batterySaverDetailText: String {
        if controller.batteryAutoSaver {
            return "Uses Parakeet 110M below \(controller.batterySaverThreshold)% at listener startup. \(controller.batteryStatusText)."
        }
        return "Off. Your selected model stays active. \(controller.batteryStatusText)."
    }

    private var accessibilityDetailText: String {
        if controller.runningFromDiskImage {
            return "Running from the DMG. Drag to Applications before approving so macOS trusts the right copy."
        }
        if controller.accessibilityTrusted {
            return "Allowed for this copy of OpenWords."
        }
        return "Needs approval. If OpenWords already appears enabled, click Reset, then Request again."
    }

    private var microphoneText: String {
        switch controller.microphoneStatus {
        case .authorized: return "Allowed"
        case .denied, .restricted: return "Needs approval"
        case .notDetermined: return "Not asked yet"
        @unknown default: return "Unknown"
        }
    }
}

private struct AppIconView: View {
    var body: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .shadow(color: Color.black.opacity(0.18), radius: 10, y: 5)
    }
}

private struct SetupWizard: View {
    @ObservedObject var controller: OpenWordsController
    @Binding var setupComplete: Bool
    @State private var openAtLogin = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text("OPENWORDS")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.7)
                    .foregroundStyle(accent)
                Text("Set up dictation.")
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                Text("Allow the macOS permissions OpenWords needs to listen while you hold Fn and paste into the active app.")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                permissionRow(
                    symbol: "mic.fill",
                    title: "Microphone",
                    status: microphoneText,
                    actionTitle: controller.microphoneStatus == .notDetermined ? "Allow" : "Settings",
                    action: {
                        if controller.microphoneStatus == .notDetermined {
                            controller.requestMicrophone()
                        } else {
                            controller.openMicrophoneSettings()
                        }
                    }
                )

                permissionRow(
                    symbol: "hand.point.up.left.fill",
                    title: "Accessibility",
                    status: controller.accessibilityTrusted ? "Allowed" : "Needs approval",
                    actionTitle: "Settings",
                    action: controller.openAccessibilitySettings
                )

                permissionRow(
                    symbol: "keyboard.fill",
                    title: "Input Monitoring",
                    status: "Approve if macOS asks",
                    actionTitle: "Settings",
                    action: controller.openInputMonitoringSettings
                )

                HStack {
                    Image(systemName: "power")
                        .foregroundStyle(accent)
                        .frame(width: 28)
                    Toggle("Open OpenWords at login", isOn: $openAtLogin)
                        .onChange(of: openAtLogin) { _, value in
                            controller.setOpenAtLogin(value)
                        }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
            }
            .background(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.white.opacity(colorScheme == .light ? 0.50 : 0.12), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            HStack {
                Button("Refresh") {
                    controller.refresh()
                }
                Spacer()
                Button("Finish") {
                    try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: Paths.setupMarker.path, contents: Data())
                    setupComplete = true
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(30)
        .frame(width: 590, height: 480)
        .background(
            LinearGradient(
                colors: colorScheme == .light
                    ? [
                        Color(red: 0.98, green: 0.96, blue: 0.93),
                        Color(red: 0.92, green: 0.95, blue: 0.97)
                    ]
                    : [
                        Color(red: 0.08, green: 0.09, blue: 0.10),
                        Color(red: 0.12, green: 0.11, blue: 0.14)
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .onAppear {
            openAtLogin = controller.opensAtLogin
            controller.refresh()
        }
    }

    private var microphoneText: String {
        switch controller.microphoneStatus {
        case .authorized:
            return "Allowed"
        case .denied, .restricted:
            return "Needs approval"
        case .notDetermined:
            return "Not asked yet"
        @unknown default:
            return "Unknown"
        }
    }

    private func permissionRow(
        symbol: String,
        title: String,
        status: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            Image(systemName: symbol)
                .foregroundStyle(accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(status)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(actionTitle, action: action)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.secondary.opacity(0.14))
                .frame(height: 1)
                .padding(.leading, 18)
        }
    }

    private var accent: Color {
        Color(red: 0.98, green: 0.28, blue: 0.24)
    }
}

@main
private struct OpenWordsDesktopApp: App {
    init() {
        if ProcessInfo.processInfo.environment["OPENWORDS_RUN_LISTENER"] == "1" {
            runOpenWordsListener()
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    NotificationCenter.default.post(name: .openWordsCheckForUpdates, object: nil)
                }
            }
        }
        .defaultSize(width: 900, height: 720)
        .windowResizability(.contentSize)
    }
}

private extension Notification.Name {
    static let openWordsCheckForUpdates = Notification.Name("OpenWordsCheckForUpdates")
}
