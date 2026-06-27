import AppKit
import AVFoundation
import CoreGraphics
import FluidAudio
import Foundation
import Speech
import OpenWordsCore

private struct Configuration {
    let backend: String
    let transcriberPath: String
    let model: String
    let parakeetVersion: String
    let language: String
    let prompt: String
    let minDuration: TimeInterval
    let logPath: String
    let debugDirectory: String
    let saveDebugAudio: Bool
    let logTranscripts: Bool
    let replacementsPath: String

    static func load() -> Configuration {
        let env = ProcessInfo.processInfo.environment
        let defaultLogDirectory = AppPaths.applicationSupportDirectory.appendingPathComponent("logs")
        return Configuration(
            backend: env["OPENWORDS_BACKEND"] ?? "parakeet",
            transcriberPath: env["OPENWORDS_TRANSCRIBER"] ?? "/opt/homebrew/bin/whisperkit-cli",
            model: env["OPENWORDS_MODEL"] ?? "large-v3-v20240930_turbo_632MB",
            parakeetVersion: env["OPENWORDS_PARAKEET_VERSION"] ?? "v3",
            language: env["OPENWORDS_LANGUAGE"] ?? "en",
            prompt: env["OPENWORDS_PROMPT"] ?? "",
            minDuration: TimeInterval(env["OPENWORDS_MIN_DURATION"] ?? "0.35") ?? 0.35,
            logPath: env["OPENWORDS_LOG"] ?? defaultLogDirectory.appendingPathComponent("openwords.log").path,
            debugDirectory: env["OPENWORDS_DEBUG_DIR"] ?? defaultLogDirectory.path,
            saveDebugAudio: env["OPENWORDS_SAVE_DEBUG_AUDIO"] == "1",
            logTranscripts: env["OPENWORDS_LOG_TRANSCRIPTS"] == "1",
            replacementsPath: env["OPENWORDS_REPLACEMENTS_FILE"] ?? AppPaths.replacementsFile.path
        )
    }
}

private enum AppPaths {
    static var applicationSupportDirectory: URL {
        let baseDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return baseDirectory.appendingPathComponent("OpenWords", isDirectory: true)
    }

    static var lastTranscriptFile: URL {
        applicationSupportDirectory.appendingPathComponent("last-transcript.txt")
    }

    static var replacementsFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/openwords/replacements.tsv")
    }
}

private enum Version {
    static let current = "0.1.0"
}

private struct UsageStats: Codable {
    var dictations: Int
    var totalWords: Int
    var totalCharacters: Int
    var lastWords: Int
    var lastCharacters: Int
    var updatedAt: String
}

private final class StatsStore {
    private let url: URL
    private let formatter = ISO8601DateFormatter()

    init(directory: URL) {
        url = directory.appendingPathComponent("stats.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func record(transcript: String) {
        var stats = load()
        let words = transcript
            .split { !$0.isLetter && !$0.isNumber }
            .count
        let characters = transcript.count

        stats.dictations += 1
        stats.totalWords += words
        stats.totalCharacters += characters
        stats.lastWords = words
        stats.lastCharacters = characters
        stats.updatedAt = formatter.string(from: Date())

        guard let data = try? JSONEncoder().encode(stats) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    private func load() -> UsageStats {
        guard let data = try? Data(contentsOf: url),
              let stats = try? JSONDecoder().decode(UsageStats.self, from: data)
        else {
            return UsageStats(
                dictations: 0,
                totalWords: 0,
                totalCharacters: 0,
                lastWords: 0,
                lastCharacters: 0,
                updatedAt: ""
            )
        }
        return stats
    }
}

private struct StreamingTranscriptionUpdate: Sendable {
    let text: String
    let isFinal: Bool
}

private final class AudioRecorder {
    private var recorder: AVAudioRecorder?
    private var startDate: Date?

    func start() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openwords-\(UUID().uuidString).wav")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]

        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = false
        guard recorder.record() else {
            throw RuntimeError("Could not start microphone recording.")
        }

        self.recorder = recorder
        self.startDate = Date()
        return url
    }

    func stop() -> TimeInterval {
        recorder?.stop()
        recorder = nil

        let duration = startDate.map { Date().timeIntervalSince($0) } ?? 0
        startDate = nil
        return duration
    }
}

private final class WhisperKitCLI {
    private let config: Configuration
    private let logger: FileLogger

    init(config: Configuration, logger: FileLogger) {
        self.config = config
        self.logger = logger
    }

    func transcribe(audioURL: URL) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: config.transcriberPath) else {
            throw RuntimeError("Missing executable at \(config.transcriberPath). Install it with: brew install whisperkit-cli")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.transcriberPath)
        process.arguments = WhisperKitArguments.build(
            audioPath: audioURL.path,
            model: config.model,
            language: config.language,
            prompt: config.prompt
        )

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        logger.log("WhisperKit stdout bytes: \(output.utf8.count), stderr bytes: \(error.utf8.count), status: \(process.terminationStatus)")
        if config.logTranscripts {
            logger.writeDebugFile(name: "last-whisperkit-stdout.txt", contents: output)
            logger.writeDebugFile(name: "last-whisperkit-stderr.txt", contents: error)
        }

        guard process.terminationStatus == 0 else {
            throw RuntimeError(error.isEmpty ? output : error)
        }

        let transcript = TranscriptParser.extractTranscript(from: output)
        if transcript.isEmpty {
            throw RuntimeError("Transcription finished, but no text was returned.")
        }
        return transcript
    }
}

private actor ParakeetBatchTranscriber {
    private let versionName: String
    private let languageName: String
    private let logTranscripts: Bool
    private let logger: FileLogger
    private var manager: AsrManager?

    init(versionName: String, languageName: String, logTranscripts: Bool, logger: FileLogger) {
        self.versionName = versionName
        self.languageName = languageName
        self.logTranscripts = logTranscripts
        self.logger = logger
    }

    func transcribe(audioURL: URL) async throws -> String {
        let manager = try await loadedManager()
        var decoderState = TdtDecoderState.make(decoderLayers: 2)
        let startDate = Date()
        let result = try await manager.transcribe(
            audioURL,
            decoderState: &decoderState,
            language: parakeetLanguage
        )
        let elapsed = Date().timeIntervalSince(startDate)
        logger.log(
            String(
                format: "Parakeet transcript in %.2fs, audio %.2fs, RTFx %.2f, confidence %.3f",
                elapsed,
                result.duration,
                result.rtfx,
                result.confidence
            )
        )
        if logTranscripts {
            logger.writeDebugFile(name: "last-parakeet-output.txt", contents: result.text)
        }

        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw RuntimeError("Parakeet finished, but no text was returned.")
        }
        return text
    }

    func prepare() async throws {
        _ = try await loadedManager()
    }

    private func loadedManager() async throws -> AsrManager {
        if let manager {
            return manager
        }

        let version = parakeetVersion
        logger.log("Loading Parakeet \(versionName) models through FluidAudio...")
        let models = try await AsrModels.downloadAndLoad(version: version)
        let newManager = AsrManager(config: .default)
        try await newManager.loadModels(models)
        manager = newManager
        logger.log("Parakeet \(versionName) models loaded.")
        return newManager
    }

    private var parakeetVersion: AsrModelVersion {
        switch versionName.lowercased() {
        case "v2":
            return .v2
        case "tdtctc110m", "tdt-ctc-110m", "110m":
            return .tdtCtc110m
        default:
            return .v3
        }
    }

    private var parakeetLanguage: Language? {
        if languageName.lowercased().hasPrefix("en") {
            return .english
        }
        return nil
    }
}

@available(macOS 26.0, *)
private final class AppleSpeechStreamer: @unchecked Sendable {
    private let languageIdentifier: String
    private let logTranscripts: Bool
    private let logger: FileLogger
    private let updateHandler: @Sendable (StreamingTranscriptionUpdate) -> Void

    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var transcriber: DictationTranscriber?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultTask: Task<Void, Never>?
    private var analyzerTask: Task<Void, Never>?
    private var finalizedTranscript = ""
    private var volatileTranscript = ""
    private let stateQueue = DispatchQueue(label: "openwords.apple-speech.state")

    init(
        languageIdentifier: String,
        logTranscripts: Bool,
        logger: FileLogger,
        updateHandler: @escaping @Sendable (StreamingTranscriptionUpdate) -> Void
    ) {
        self.languageIdentifier = languageIdentifier
        self.logTranscripts = logTranscripts
        self.logger = logger
        self.updateHandler = updateHandler
    }

    func start() async throws {
        resetTranscript()

        let requestedLocale = Locale(identifier: languageIdentifier)
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
            throw RuntimeError("Apple DictationTranscriber does not support locale \(languageIdentifier).")
        }

        let transcriber = DictationTranscriber(
            locale: locale,
            contentHints: [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: []
        )
        let modules: [any SpeechModule] = [transcriber]

        try await ensureSpeechAssets(for: modules)

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard let speechFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules,
            considering: inputFormat
        ) else {
            throw RuntimeError("Apple Speech could not provide a compatible microphone audio format.")
        }

        let inputStream = AsyncStream<AnalyzerInput> { continuation in
            self.continuation = continuation
            continuation.onTermination = { _ in
                self.logger.log("Apple Speech input stream terminated.")
            }
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        )
        try await analyzer.prepareToAnalyze(in: speechFormat)

        resultTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    let combined = self.updateTranscript(with: text, isFinal: result.isFinal)
                    if result.isFinal {
                        self.logTranscriptEvent("Apple Speech final", text: combined)
                    }
                    self.updateHandler(StreamingTranscriptionUpdate(text: combined, isFinal: result.isFinal))
                }
            } catch {
                self.logger.log("Apple Speech result stream failed: \(error.localizedDescription)")
            }
        }

        analyzerTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                self.logger.log("Apple Speech analyzer failed: \(error.localizedDescription)")
            }
        }

        let converter = AVAudioConverter(from: inputFormat, to: speechFormat)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }

            let outputBuffer: AVAudioPCMBuffer?
            if inputFormat == speechFormat {
                outputBuffer = buffer.deepCopy()
            } else {
                outputBuffer = self.convert(buffer: buffer, using: converter, to: speechFormat)
            }

            guard let outputBuffer else {
                return
            }

            self.continuation?.yield(AnalyzerInput(buffer: outputBuffer))
        }

        try engine.start()

        self.engine = engine
        self.analyzer = analyzer
        self.transcriber = transcriber
        logger.log("Apple Speech streaming started with locale \(locale.identifier).")
    }

    func stop() async throws -> String {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil

        continuation?.finish()
        continuation = nil

        try await analyzer?.finalizeAndFinishThroughEndOfInput()
        await analyzerTask?.value
        await resultTask?.value

        resultTask = nil
        analyzerTask = nil
        analyzer = nil
        transcriber = nil

        let transcript = currentTranscript()
        logTranscriptEvent("Apple Speech final transcript", text: transcript)
        return transcript
    }

    func cancel() async {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        continuation?.finish()
        continuation = nil
        await analyzer?.cancelAndFinishNow()
        resultTask?.cancel()
        analyzerTask?.cancel()
        resultTask = nil
        analyzerTask = nil
        analyzer = nil
        transcriber = nil
        resetTranscript()
    }

    private func ensureSpeechAssets(for modules: [any SpeechModule]) async throws {
        let status = await AssetInventory.status(forModules: modules)
        logger.log("Apple Speech asset status: \(status)")

        switch status {
        case .installed:
            return
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                logger.log("Downloading Apple Speech assets...")
                try await request.downloadAndInstall()
                logger.log("Apple Speech assets installed.")
            }
        case .unsupported:
            throw RuntimeError("Apple Speech does not support locale \(languageIdentifier).")
        @unknown default:
            throw RuntimeError("Unknown Apple Speech asset status.")
        }
    }

    private func convert(
        buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter?,
        to outputFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter else {
            return nil
        }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 512
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var didProvideInput = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        var error: NSError?
        converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)
        if let error {
            logger.log("Audio conversion failed: \(error.localizedDescription)")
            return nil
        }

        return outputBuffer
    }

    private func resetTranscript() {
        stateQueue.sync {
            finalizedTranscript = ""
            volatileTranscript = ""
        }
    }

    private func updateTranscript(with text: String, isFinal: Bool) -> String {
        stateQueue.sync {
            if isFinal {
                finalizedTranscript = appendTranscript(finalizedTranscript, text)
                volatileTranscript = ""
            } else {
                volatileTranscript = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            return currentTranscriptLocked()
        }
    }

    private func currentTranscript() -> String {
        stateQueue.sync {
            currentTranscriptLocked()
        }
    }

    private func currentTranscriptLocked() -> String {
        appendTranscript(finalizedTranscript, volatileTranscript)
    }

    private func appendTranscript(_ left: String, _ right: String) -> String {
        let trimmedLeft = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRight = right.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedLeft.isEmpty {
            return trimmedRight
        }
        if trimmedRight.isEmpty {
            return trimmedLeft
        }
        return trimmedLeft + " " + trimmedRight
    }

    private func logTranscriptEvent(_ event: String, text: String) {
        if logTranscripts {
            logger.log("\(event): \(text)")
        } else {
            logger.log("\(event): \(text.count) characters")
        }
    }
}

private extension AVAudioPCMBuffer {
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
            return nil
        }

        copy.frameLength = frameLength
        let frameCount = Int(frameLength)
        let channelCount = Int(format.channelCount)

        if let source = floatChannelData, let destination = copy.floatChannelData {
            for channel in 0..<channelCount {
                destination[channel].update(from: source[channel], count: frameCount)
            }
        } else if let source = int16ChannelData, let destination = copy.int16ChannelData {
            for channel in 0..<channelCount {
                destination[channel].update(from: source[channel], count: frameCount)
            }
        } else if let source = int32ChannelData, let destination = copy.int32ChannelData {
            for channel in 0..<channelCount {
                destination[channel].update(from: source[channel], count: frameCount)
            }
        }

        return copy
    }
}

private final class PasteboardTyper {
    func paste(_ text: String) {
        guard !text.isEmpty else {
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    func pressEnter() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}

private final class FileLogger {
    private let url: URL
    private let debugDirectory: URL
    private let formatter: ISO8601DateFormatter

    init(path: String, debugDirectory: String) {
        url = URL(fileURLWithPath: path)
        self.debugDirectory = URL(fileURLWithPath: debugDirectory)
        formatter = ISO8601DateFormatter()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: self.debugDirectory, withIntermediateDirectories: true)
    }

    func log(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        FileHandle.standardOutput.write(Data(line.utf8))

        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }

        guard let handle = try? FileHandle(forWritingTo: url) else {
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    func writeDebugFile(name: String, contents: String) {
        let fileURL = debugDirectory.appendingPathComponent(name)
        try? contents.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}

private enum OverlayState {
    case recording
    case transcribing
}

private final class DictationOverlay {
    private let window: NSPanel
    private let contentView = DictationOverlayView()
    private var hideWorkItem: DispatchWorkItem?
    private var isVisible = false

    init() {
        window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 92, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.hidesOnDeactivate = false
        window.contentView = contentView
        positionWindow()
    }

    func showRecording() {
        show(state: .recording)
    }

    func showTranscribing() {
        show(state: .transcribing)
    }

    func hide(after delay: TimeInterval = 0.15) {
        hideWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.contentView.stopAnimating()
            self.window.orderOut(nil)
            self.isVisible = false
        }
        hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func show(state: OverlayState) {
        hideWorkItem?.cancel()
        positionWindow()
        contentView.state = state
        contentView.startAnimating()

        if isVisible {
            window.orderFrontRegardless()
        } else {
            isVisible = true
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                window.animator().alphaValue = 1
            }
        }
    }

    private func positionWindow() {
        guard let screen = NSScreen.main else {
            return
        }

        let frame = screen.visibleFrame
        let size = window.frame.size
        let x = frame.midX - size.width / 2
        let y = frame.minY + 44
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class DictationOverlayView: NSView {
    var state: OverlayState = .recording {
        didSet { needsDisplay = true }
    }

    private var phase: CGFloat = 0
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    func startAnimating() {
        guard timer == nil else {
            return
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            phase += 0.16
            needsDisplay = true
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func stopAnimating() {
        timer?.invalidate()
        timer = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let bounds = bounds.insetBy(dx: 1, dy: 1)
        let pill = NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18)
        NSColor(calibratedWhite: 0.06, alpha: 0.92).setFill()
        pill.fill()

        NSColor(calibratedWhite: 1.0, alpha: 0.10).setStroke()
        pill.lineWidth = 1
        pill.stroke()

        switch state {
        case .recording:
            drawListeningIndicator()
        case .transcribing:
            drawTranscribingIndicator()
        }
    }

    private func drawListeningIndicator() {
        let pulse = (sin(phase) + 1) / 2
        let dotRadius = 5 + pulse * 2
        let dotRect = NSRect(
            x: 18 - dotRadius / 2,
            y: bounds.midY - dotRadius / 2,
            width: dotRadius,
            height: dotRadius
        )
        NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.52, alpha: 1).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let startX: CGFloat = 34
        let midY = bounds.midY
        let maxHeight: CGFloat = 18

        for index in 0..<4 {
            let wave = (sin(phase + CGFloat(index) * 0.72) + 1) / 2
            let height = 5 + wave * maxHeight
            let rect = NSRect(
                x: startX + CGFloat(index) * 10,
                y: midY - height / 2,
                width: 4,
                height: height
            )
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            let alpha = 0.50 + wave * 0.45
            NSColor(calibratedWhite: 1, alpha: alpha).setFill()
            path.fill()
        }
    }

    private func drawTranscribingIndicator() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius: CGFloat = 9
        let startAngle = phase * 58
        let path = NSBezierPath()
        path.lineWidth = 3
        path.lineCapStyle = .round
        path.appendArc(
            withCenter: center,
            radius: radius,
            startAngle: startAngle,
            endAngle: startAngle + 270,
            clockwise: false
        )
        NSColor(calibratedRed: 0.43, green: 0.61, blue: 1.00, alpha: 1).setStroke()
        path.stroke()
    }
}

private final class OpenWordsApp: @unchecked Sendable {
    private let config = Configuration.load()
    private let recorder = AudioRecorder()
    private let pasteboardTyper = PasteboardTyper()
    private let overlay = DictationOverlay()
    private lazy var logger = FileLogger(path: config.logPath, debugDirectory: config.debugDirectory)
    private lazy var statsStore = StatsStore(directory: AppPaths.applicationSupportDirectory)
    private var hotKey = FnKeyStateMachine()
    private var currentAudioURL: URL?
    private var appleStreamer: Any?
    private var recordingStartDate: Date?
    private lazy var transcriber = WhisperKitCLI(config: config, logger: logger)
    private lazy var parakeetTranscriber = ParakeetBatchTranscriber(
        versionName: config.parakeetVersion,
        languageName: config.language,
        logTranscripts: config.logTranscripts,
        logger: logger
    )

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    deinit {
        stop()
    }

    func run() {
        start(runLoop: true)
    }

    func start(runLoop: Bool = false) {
        if runLoop {
            NSApplication.shared.setActivationPolicy(.accessory)
        }

        if runDiagnosticIfRequested() {
            return
        }

        guard requestAccessibilityAccess() else {
            log("Accessibility permission is required. Enable it for Terminal/Codex in System Settings > Privacy & Security > Accessibility, then rerun ./scripts/run.sh")
            return
        }

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            log("Could not create event tap. Check Input Monitoring and Accessibility permissions.")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        self.eventTap = eventTap
        self.runLoopSource = source

        log("OpenWords is running. Hold Fn to dictate, release Fn to paste. Press Ctrl+C to quit.")
        log("Version: \(Version.current)")
        log("Backend: \(config.backend)")
        if config.backend.lowercased() == "parakeet" {
            log("Parakeet version: \(config.parakeetVersion)")
        }
        log("Model: \(config.model)")
        log("Language: \(config.language)")
        prewarmBatchTranscriberIfNeeded()

        if runLoop {
            CFRunLoopRun()
        }
    }

    func stop() {
        if let eventTap = eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        log("OpenWords listener stopped.")
    }

    private func requestAccessibilityAccess() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private func handle(flags: CGEventFlags) {
        let isFnDown = flags.contains(.maskSecondaryFn)
        guard let action = hotKey.update(isFnDown: isFnDown) else {
            return
        }

        switch action {
        case .startRecording:
            if shouldUseAppleStreaming {
                startAppleStreaming()
                return
            }

            do {
                currentAudioURL = try recorder.start()
                DispatchQueue.main.async {
                    self.overlay.showRecording()
                }
                log("Listening...")
            } catch {
                DispatchQueue.main.async {
                    self.overlay.hide()
                }
                log("Recording failed: \(error.localizedDescription)")
            }
        case .stopRecording:
            if shouldUseAppleStreaming {
                stopAppleStreaming()
                return
            }

            let duration = recorder.stop()
            log(String(format: "Stopped recording after %.2fs", duration))
            guard duration >= config.minDuration, let audioURL = currentAudioURL else {
                currentAudioURL = nil
                DispatchQueue.main.async {
                    self.overlay.hide()
                }
                return
            }
            currentAudioURL = nil
            DispatchQueue.main.async {
                self.overlay.showTranscribing()
            }
            log("Recorded audio: \(audioURL.path)")
            transcribeAndPaste(audioURL: audioURL)
        }
    }

    private var shouldUseAppleStreaming: Bool {
        config.backend.lowercased() == "apple"
    }

    private func prewarmBatchTranscriberIfNeeded() {
        guard config.backend.lowercased() == "parakeet" else {
            return
        }

        Task.detached(priority: .utility) { [self] in
            do {
                try await parakeetTranscriber.prepare()
            } catch {
                log("Parakeet prewarm failed: \(error.localizedDescription)")
            }
        }
    }

    private func startAppleStreaming() {
        guard #available(macOS 26.0, *) else {
            log("Apple streaming requires macOS 26. Falling back to WhisperKit is not automatic in this build.")
            return
        }

        recordingStartDate = Date()
        DispatchQueue.main.async {
            self.overlay.showRecording()
        }
        log("Apple Speech listening...")

        Task { [weak self] in
            guard let self else { return }
            do {
                let streamer = AppleSpeechStreamer(
                    languageIdentifier: self.config.language,
                    logTranscripts: self.config.logTranscripts,
                    logger: self.logger
                ) { _ in }
                self.appleStreamer = streamer
                try await streamer.start()
            } catch {
                self.log("Apple Speech start failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.overlay.hide()
                }
            }
        }
    }

    private func stopAppleStreaming() {
        guard #available(macOS 26.0, *) else {
            return
        }

        let duration = recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartDate = nil
        log(String(format: "Apple Speech stopped after %.2fs", duration))

        guard duration >= config.minDuration else {
            if let streamer = appleStreamer as? AppleSpeechStreamer {
                Task { await streamer.cancel() }
            }
            appleStreamer = nil
            DispatchQueue.main.async {
                self.overlay.hide()
            }
            return
        }

        guard let streamer = appleStreamer as? AppleSpeechStreamer else {
            log("Apple Speech stop requested before streamer finished starting.")
            DispatchQueue.main.async {
                self.overlay.hide()
            }
            return
        }

        appleStreamer = nil
        DispatchQueue.main.async {
            self.overlay.showTranscribing()
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let transcript = try await streamer.stop()
                let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.log("Apple Speech returned an empty transcript.")
                    DispatchQueue.main.async {
                        self.overlay.hide()
                    }
                    return
                }

                let formatted = SmartFormatter.formatWithActions(trimmed)
                DispatchQueue.main.async {
                    self.deliver(formatted)
                    self.overlay.hide(after: 0.25)
                }
            } catch {
                self.log("Apple Speech stop failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.overlay.hide()
                }
            }
        }
    }

    private func transcribeAndPaste(audioURL: URL) {
        Task.detached(priority: .userInitiated) { [self] in
            do {
                log("Transcribing...")
                copyDebugAudio(from: audioURL)
                let formatted = SmartFormatter.formatWithActions(try await transcribeBatch(audioURL: audioURL))
                DispatchQueue.main.async {
                    self.deliver(formatted)
                    self.overlay.hide(after: 0.25)
                }
            } catch {
                DispatchQueue.main.async {
                    self.overlay.hide()
                }
                self.log("Transcription failed: \(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: audioURL)
        }
    }

    private func deliver(_ formatted: FormattedTranscript) {
        guard !formatted.text.isEmpty || formatted.shouldPressEnter else {
            log("Transcript was empty after formatting.")
            return
        }

        let text = applyUserReplacements(to: formatted.text)

        if !text.isEmpty {
            pasteboardTyper.paste(text)
            saveLastTranscript(text)
            statsStore.record(transcript: text)
            logTranscriptEvent("Pasted", text: text)
        }

        if formatted.shouldPressEnter {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                self.pasteboardTyper.pressEnter()
                self.log("Pressed Enter command.")
            }
        }
    }

    private func applyUserReplacements(to text: String) -> String {
        guard let file = try? String(contentsOfFile: config.replacementsPath) else {
            return text
        }

        let replacements = TextReplacements.parse(file)
        guard !replacements.isEmpty else {
            return text
        }

        return TextReplacements.apply(replacements, to: text)
    }

    private func saveLastTranscript(_ transcript: String) {
        try? FileManager.default.createDirectory(at: AppPaths.applicationSupportDirectory, withIntermediateDirectories: true)
        try? transcript.write(to: AppPaths.lastTranscriptFile, atomically: true, encoding: .utf8)
    }

    private func transcribeBatch(audioURL: URL) async throws -> String {
        switch config.backend.lowercased() {
        case "parakeet":
            return try await parakeetTranscriber.transcribe(audioURL: audioURL)
        case "whisperkit":
            return try transcriber.transcribe(audioURL: audioURL)
        default:
            log("Unknown backend \(config.backend). Falling back to WhisperKit batch transcription.")
            return try transcriber.transcribe(audioURL: audioURL)
        }
    }

    fileprivate func receive(event: CGEvent) {
        handle(flags: event.flags)
    }

    private func log(_ message: String) {
        logger.log(message)
    }

    private func copyDebugAudio(from audioURL: URL) {
        guard config.saveDebugAudio else {
            return
        }

        let debugURL = URL(fileURLWithPath: config.debugDirectory).appendingPathComponent("last-recording.wav")
        try? FileManager.default.removeItem(at: debugURL)
        do {
            try FileManager.default.copyItem(at: audioURL, to: debugURL)
            log("Saved debug audio: \(debugURL.path)")
        } catch {
            log("Could not save debug audio: \(error.localizedDescription)")
        }
    }

    private func logTranscriptEvent(_ event: String, text: String) {
        if config.logTranscripts {
            log("\(event): \(text)")
        } else {
            log("\(event) transcript (\(text.count) characters).")
        }
    }

    private func runDiagnosticIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--diagnose"),
              index + 1 < arguments.count
        else {
            return false
        }

        switch arguments[index + 1] {
        case "version":
            log("OpenWords \(Version.current)")
        case "paste":
            let text = arguments.dropFirst(index + 2).joined(separator: " ")
            pasteboardTyper.paste(text.isEmpty ? "OpenWords paste diagnostic" : text)
            log("Ran paste diagnostic.")
        case "permissions":
            log("Accessibility trusted: \(AXIsProcessTrusted())")
            log("Microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
        case "parakeet-file":
            guard index + 2 < arguments.count else {
                log("Missing file path. Use --diagnose parakeet-file /path/to/audio.wav")
                return true
            }
            diagnoseParakeetFile(URL(fileURLWithPath: arguments[index + 2]))
        default:
            log("Unknown diagnostic. Use --diagnose version, --diagnose paste, --diagnose permissions, or --diagnose parakeet-file.")
        }
        return true
    }

    private func diagnoseParakeetFile(_ audioURL: URL) {
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached(priority: .userInitiated) { [self] in
            do {
                let transcript = try await parakeetTranscriber.transcribe(audioURL: audioURL)
                log("Parakeet diagnostic transcript: \(transcript)")
            } catch {
                log("Parakeet diagnostic failed: \(error.localizedDescription)")
            }
            semaphore.signal()
        }

        semaphore.wait()
    }
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard type == .flagsChanged, let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let app = Unmanaged<OpenWordsApp>.fromOpaque(userInfo).takeUnretainedValue()
    app.receive(event: event)
    return Unmanaged.passUnretained(event)
}

private struct RuntimeError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}


public func runOpenWordsListener() {
    OpenWordsApp().run()
}

public final class OpenWordsListener: @unchecked Sendable {
    private static var shared: OpenWordsApp?
    private static let lock = NSLock()

    public static func start() {
        lock.lock()
        defer { lock.unlock() }

        guard shared == nil else { return }
        let listener = OpenWordsApp()
        shared = listener
        listener.start(runLoop: false)
    }

    public static func stop() {
        lock.lock()
        defer { lock.unlock() }

        shared?.stop()
        shared = nil
    }

    public static func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return shared != nil
    }
}
