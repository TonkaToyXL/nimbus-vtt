import Foundation
import AppKit

struct AudioDevice: Identifiable, Equatable {
    let index: Int
    let name: String
    let blocked: Bool
    let isDefault: Bool

    var id: Int { index }
    var label: String {
        var parts = [name]
        if isDefault { parts.append("(system default)") }
        if blocked { parts.append("(excluded by default)") }
        return parts.joined(separator: " ")
    }
}

final class FramedIPCBuffer {
    enum ReadError: Error {
        case closed
        case payloadTooLarge
    }

    private let lock = NSLock()
    private var bytes = Data()
    private var closed = false

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        bytes.append(data)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        bytes = Data()
    }

    func nextFrame() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw ReadError.closed }
        guard bytes.count >= 4 else { return nil }

        let start = bytes.startIndex
        let payloadStart = start + 4
        let length = bytes[start..<payloadStart].reduce(0) { ($0 << 8) | Int($1) }
        guard length <= 5 * 1024 * 1024 else { throw ReadError.payloadTooLarge }
        guard bytes.count - 4 >= length else { return nil }

        let end = payloadStart + length
        let message = Data(bytes[payloadStart..<end])
        bytes.removeFirst(4 + length)
        return message
    }
}

private final class WhisperServer {
    let process = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    let buffer = FramedIPCBuffer()
    let startedAt = DispatchTime.now()
    var stopping = false

    func readMessage(until deadline: DispatchTime) -> Data? {
        while DispatchTime.now() < deadline {
            do {
                if let frame = try buffer.nextFrame() { return frame }
            } catch {
                return nil
            }
            guard process.isRunning else { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }
}

struct TranscriptionAttempt: Equatable {
    enum Stage {
        case server
        case fallback
    }

    let requestID: UUID
    let stage: Stage
    let deadline: DispatchTime

    init(requestID: UUID = UUID(), stage: Stage, now: DispatchTime = .now()) {
        self.requestID = requestID
        self.stage = stage
        self.deadline = now + .seconds(20)
    }

    func fallback(now: DispatchTime = .now()) -> Self {
        Self(requestID: requestID, stage: .fallback, now: now)
    }

    func hasExpired(at now: DispatchTime = .now()) -> Bool {
        now >= deadline
    }
}

struct RecordingDirectory {
    let url: URL

    init(parent: URL = FileManager.default.temporaryDirectory) throws {
        var template = parent.appendingPathComponent("app.nimbusvtt.NimbusVTT.XXXXXX").path.utf8CString
        let path = try template.withUnsafeMutableBufferPointer { buffer in
            guard let directory = mkdtemp(buffer.baseAddress!) else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return String(cString: directory)
        }
        url = URL(fileURLWithPath: path, isDirectory: true)
    }

    func nextWAV() -> URL {
        url.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
    }

    func remove(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        }
    }
}

private final class PipeRead {
    var data = Data()
}

func collectTranscriptionOutput(
    from process: Process,
    stdout: Pipe,
    stderr: Pipe,
    completion: @escaping (Int32, Data, Data) -> Void
) {
    let errorOutput = PipeRead()
    let readError = DispatchWorkItem {
        errorOutput.data = stderr.fileHandleForReading.readDataToEndOfFile()
    }
    DispatchQueue.global().async(execute: readError)
    DispatchQueue.global().async {
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        readError.wait()
        process.waitUntilExit()
        completion(process.terminationStatus, output, errorOutput.data)
    }
}

func terminateWithEscalation(_ process: Process, grace: DispatchTimeInterval = .seconds(2)) {
    guard process.isRunning else { return }
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

class RecorderManager: ObservableObject {
    enum State: String, CaseIterable {
        case idle = "VTT"
        case recording = "REC"
        case transcribing = "TXT"
    }

    @Published var state: State = .idle
    @Published var lastTranscription: String = ""
    @Published var lastError: String = ""
    @Published var isWhisperServerReady: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var activeMicName: String = "—"
    @Published var audioDevices: [AudioDevice] = []
    @Published var transcriptionHistory: [String] = []
    private(set) var sessionCount = 0
    private(set) var totalCharsTranscribed = 0

    private var recordProcess: Process?
    private var rmsBuffer = ""
    private var transcribeProcess: Process?
    private var stoppingFallbacks: [ObjectIdentifier: Process] = [:]
    private var server: WhisperServer?
    private var serverReady = false
    private let serverQueue = DispatchQueue(label: "app.nimbusvtt.NimbusVTT.server")
    private var recordingDirectory: RecordingDirectory?
    private var audioURL: URL?
    private var pasteTarget: PasteTarget?
    private var stopWatchdogWorkItem: DispatchWorkItem?
    private var transcribeWatchdogWorkItem: DispatchWorkItem?
    private var transcriptionAttempt: TranscriptionAttempt?
    private var isQuitting = false
    private var serverRestartCount = 0
    private var hasRefreshedActiveMicThisSession = false

    weak var settings: AppSettings?

    private func configureProcessEnvironment(_ process: Process) {
        var env = ProcessInfo.processInfo.environment
        let brewBin = "/opt/homebrew/bin"
        let usrLocalBin = "/usr/local/bin"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !path.contains(brewBin) {
            env["PATH"] = "\(brewBin):\(usrLocalBin):\(path)"
        }
        process.environment = env
    }

    var toggleButtonLabel: String {
        switch state {
        case .idle: return "Start Recording"
        case .recording: return "Stop Recording"
        case .transcribing: return "Transcribing\u{2026}"
        }
    }

    var statusDescription: String {
        switch state {
        case .idle: return "Nimbus VTT — Ready"
        case .recording: return "Nimbus VTT — Recording\u{2026}"
        case .transcribing: return "Nimbus VTT — Transcribing\u{2026}"
        }
    }

    init() {
        HotkeyManager.shared.recorder = self
        accessibilityGranted = PasteManager.shared.isAccessibilityTrusted()

        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("VTTAccessibilityChanged"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            if let granted = notification.object as? Bool {
                self?.accessibilityGranted = granted
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.accessibilityGranted = PasteManager.shared.isAccessibilityTrusted()
            AppState.shared.settings?.reloadFromDisk()
            AppState.shared.hotkeyManager?.register()
        }

        refreshActiveMic()
    }

    func refreshActiveMic(force: Bool = false) {
        if !force && hasRefreshedActiveMicThisSession { return }
        hasRefreshedActiveMicThisSession = true

        guard let python = venvPythonPath(), let cli = cliScriptPath() else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [cli, "mic"]
            self?.configureProcessEnvironment(process)

            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = Pipe()

            do {
                try process.run()
                process.waitUntilExit()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                guard let line = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !line.isEmpty,
                      let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let name = json["name"] as? String, !name.isEmpty else {
                    return
                }
                DispatchQueue.main.async {
                    self?.activeMicName = name
                }
            } catch {
                VTTLogger.log("mic refresh failed", ["error": error.localizedDescription])
            }
        }
    }

    func refreshAudioDevices() {
        guard let python = venvPythonPath(), let cli = cliScriptPath() else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [cli, "devices", "--json"]
            self?.configureProcessEnvironment(process)

            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = Pipe()

            do {
                try process.run()
                process.waitUntilExit()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let devices = json["devices"] as? [[String: Any]] else {
                    return
                }
                let parsed = devices.compactMap { dict -> AudioDevice? in
                    guard let index = dict["index"] as? Int,
                          let name = dict["name"] as? String else { return nil }
                    let blocked = dict["blocked"] as? Bool ?? false
                    let isDefault = dict["default"] as? Bool ?? false
                    return AudioDevice(index: index, name: name, blocked: blocked, isDefault: isDefault)
                }
                DispatchQueue.main.async {
                    self?.audioDevices = parsed
                }
            } catch {
                VTTLogger.log("device list failed", ["error": error.localizedDescription])
            }
        }
    }

    func startServer() {
        guard !isQuitting, server == nil, checkSetup() else { return }
        guard let python = venvPythonPath(), let cli = cliScriptPath() else { return }

        let session = WhisperServer()
        guard fcntl(session.stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            VTTLogger.log("server start failed", ["reason": "could not suppress SIGPIPE", "errno": errno])
            return
        }
        let process = session.process
        let errPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [cli, "serve", "--framed"]
        configureProcessEnvironment(process)
        process.standardInput = session.stdin
        process.standardOutput = session.stdout
        process.standardError = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let line = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !line.isEmpty {
                VTTLogger.log("server", ["msg": line])
            }
        }

        do {
            try process.run()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            VTTLogger.log("server start failed", ["error": error.localizedDescription])
            return
        }

        server = session
        serverReady = false
        isWhisperServerReady = false
        session.stdout.fileHandleForReading.readabilityHandler = { [weak session] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                session?.buffer.close()
                return
            }
            session?.buffer.append(data)
        }

        let readyDeadline = DispatchTime.now() + 120
        serverQueue.async { [weak self] in
            let ready = session.readMessage(until: readyDeadline)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ready"] as? Bool
            DispatchQueue.main.async {
                guard let self, self.server === session, !session.stopping else { return }
                if ready == true, process.isRunning {
                    self.serverReady = true
                    self.isWhisperServerReady = true
                    if self.lastError.contains("Whisper server crashed") {
                        self.lastError = ""
                    }
                    VTTLogger.log("server ready")
                } else {
                    self.stopServer(session, reason: "ready timeout or invalid response")
                }
            }
        }

        DispatchQueue.global().async { [weak self] in
            process.waitUntilExit()
            DispatchQueue.main.async {
                self?.handleServerExit(session)
            }
        }
    }

    private func stopServer(_ session: WhisperServer, reason: String) {
        guard server === session, !session.stopping else { return }
        VTTLogger.log("server recovery requested", ["reason": reason])
        session.stopping = true
        serverReady = false
        isWhisperServerReady = false
        session.buffer.close()
        terminateWithEscalation(session.process)
    }

    private func handleServerExit(_ session: WhisperServer) {
        guard server === session else { return }
        VTTLogger.log("server exited", ["status": session.process.terminationStatus])
        if DispatchTime.now() > session.startedAt + 30, !session.stopping {
            serverRestartCount = 0
        }
        session.buffer.close()
        session.stdout.fileHandleForReading.readabilityHandler = nil
        server = nil
        serverReady = false
        isWhisperServerReady = false

        guard !isQuitting else { return }
        guard serverRestartCount < 5 else {
            VTTLogger.log("server gave up", ["restarts": serverRestartCount])
            if state == .idle {
                lastError = "Whisper server crashed \(serverRestartCount)× — check log. Use Restart Whisper Server in Settings → Transcription."
            }
            return
        }

        let delay = pow(2.0, Double(serverRestartCount))
        serverRestartCount += 1
        VTTLogger.log("server restarting", ["attempt": serverRestartCount, "delay": delay])
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.server == nil else { return }
            self.startServer()
        }
    }

    func restartServer() {
        serverRestartCount = 0
        lastError = ""
        if let server {
            stopServer(server, reason: "restart requested")
        } else {
            startServer()
        }
    }

    func toggle() {
        switch state {
        case .idle:
            startRecording()
        case .recording:
            stopRecording()
        case .transcribing:
            break
        }
    }

    private var outputMode: String {
        settings?.outputMode ?? "paste"
    }

    private var soundEnabled: Bool {
        settings?.soundEnabled ?? true
    }

    private var notificationsEnabled: Bool {
        settings?.notificationsEnabled ?? true
    }

    private func venvPythonPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent("Library/Application Support/VoiceToText/venv/bin/python").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private func cliScriptPath() -> String? {
        let path = Bundle.main.path(forResource: "voice_to_text", ofType: "py")
        return (path != nil && !path!.isEmpty) ? path : nil
    }

    private func checkSetup() -> Bool {
        guard venvPythonPath() != nil else {
            lastError = "Python venv not found. Run build.sh --install."
            return false
        }
        guard cliScriptPath() != nil else {
            lastError = "CLI script missing from app bundle."
            return false
        }
        lastError = ""
        return true
    }

    private func startRecording() {
        guard !isQuitting, state == .idle, recordProcess == nil, checkSetup() else { return }
        guard let python = venvPythonPath(), let cli = cliScriptPath() else { return }

        refreshActiveMic()

        let url: URL
        do {
            let directory = try recordingDirectory ?? RecordingDirectory()
            recordingDirectory = directory
            url = directory.nextWAV()
            audioURL = url
        } catch {
            lastError = "Could not create a private recording directory: \(error.localizedDescription)"
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [cli, "record", "--output", url.path]
        configureProcessEnvironment(process)

        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        pasteTarget = PasteManager.shared.captureFrontmostApp()

        errPipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self, let process, self.recordProcess === process else { return }
                self.rmsBuffer += chunk
                while let nl = self.rmsBuffer.range(of: "\n") {
                    let line = String(self.rmsBuffer[..<nl.lowerBound])
                    self.rmsBuffer = String(self.rmsBuffer[nl.upperBound...])
                    self.handleRMSLine(line)
                }
            }
        }

        do {
            try process.run()
            recordProcess = process
            rmsBuffer = ""
            state = .recording
            lastError = ""

            if soundEnabled { SoundManager.shared.playStart() }
            HUDManager.shared.showRecording()
            if notificationsEnabled { NotificationManager.shared.send(title: "Nimbus VTT", body: "Listening\u{2026}") }

            DispatchQueue.global().async { [weak self] in
                process.waitUntilExit()
                DispatchQueue.main.async {
                    self?.handleRecordExit(process)
                }
            }
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            lastError = "Failed to start recording: \(error.localizedDescription)"
            cleanupAudio()
        }
    }

    private func stopRecording() {
        guard let process = recordProcess, process.isRunning, stopWatchdogWorkItem == nil else { return }
        if soundEnabled { SoundManager.shared.playStop() }

        let pid = process.processIdentifier
        VTTLogger.log("stop escalation", ["step": "SIGINT", "pid": pid])
        process.interrupt()

        let watchdog = DispatchWorkItem { [weak self, weak process] in
            guard let self, let process, self.recordProcess === process, process.isRunning else { return }
            VTTLogger.log("stop escalation", ["step": "SIGTERM", "pid": pid])
            terminateWithEscalation(process)
        }
        stopWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: watchdog)
    }

    private func handleRecordExit(_ process: Process) {
        guard !isQuitting, recordProcess === process else { return }
        recordProcess = nil
        stopWatchdogWorkItem?.cancel()
        stopWatchdogWorkItem = nil
        let status = process.terminationStatus
        VTTLogger.log("record process exited", ["status": status])

        if status == 0, let audioURL {
            transcribe(audioURL)
        } else {
            if status != 0 {
                lastError = "Recording exited with code \(status)"
                VTTLogger.log("recording error", ["code": status])
            }
            cleanupAudio()
            state = .idle
            HUDManager.shared.hide()
        }
    }

    private func cleanupAudio() {
        pasteTarget = nil
        guard let audioURL else { return }
        self.audioURL = nil
        do {
            try recordingDirectory?.remove(audioURL)
        } catch {
            VTTLogger.log("recording cleanup failed", ["error": error.localizedDescription])
        }
    }

    private func handleRMSLine(_ line: String) {
        guard let marker = line.range(of: "__RMS__") else {
            VTTLogger.log("record_cli", ["msg": line])
            return
        }
        let valStr = line[marker.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rms = Double(valStr) else { return }
        let level = min(rms * 20.0, 1.0)
        HUDManager.shared.pushAudioLevel(level)
    }

    private func transcribe(_ audioURL: URL) {
        guard transcriptionAttempt == nil else { return }
        state = .transcribing
        HUDManager.shared.showTranscribing()
        if notificationsEnabled { NotificationManager.shared.send(title: "Nimbus VTT", body: "Transcribing\u{2026}") }

        let mode = settings?.postprocessMode ?? AppSettings.defaultPostprocessMode
        if serverReady, let server, server.process.isRunning {
            let attempt = TranscriptionAttempt(stage: .server)
            activateAttempt(attempt) { [weak self, weak server] in
                self?.fallback(from: attempt, audioURL: audioURL, mode: mode, stopping: server)
            }
            transcribeViaServer(audioURL, mode: mode, attempt: attempt, session: server)
        } else {
            transcribeViaSubprocess(audioURL, mode: mode, attempt: TranscriptionAttempt(stage: .fallback))
        }
    }

    private func activateAttempt(_ attempt: TranscriptionAttempt, onTimeout: @escaping () -> Void) {
        transcribeWatchdogWorkItem?.cancel()
        transcriptionAttempt = attempt
        let watchdog = DispatchWorkItem { [weak self] in
            guard self?.transcriptionAttempt == attempt else { return }
            onTimeout()
        }
        transcribeWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: attempt.deadline, execute: watchdog)
    }

    private func clearTranscription() {
        transcribeWatchdogWorkItem?.cancel()
        transcribeWatchdogWorkItem = nil
        transcriptionAttempt = nil
        transcribeProcess = nil
        cleanupAudio()
    }

    private func failTranscription(_ error: String) {
        clearTranscription()
        lastError = error
        state = .idle
        HUDManager.shared.hide()
    }

    private func fallback(
        from attempt: TranscriptionAttempt,
        audioURL: URL,
        mode: String,
        stopping session: WhisperServer?
    ) {
        guard transcriptionAttempt == attempt else { return }
        if let session {
            stopServer(session, reason: "transcription response timed out or failed")
        }
        transcribeViaSubprocess(audioURL, mode: mode, attempt: attempt.fallback())
    }

    private func transcribeViaServer(
        _ audioURL: URL,
        mode: String,
        attempt: TranscriptionAttempt,
        session: WhisperServer
    ) {
        serverQueue.async { [weak self] in
            var response: [String: Any]?
            if !attempt.hasExpired(), session.process.isRunning {
                do {
                    var request = try JSONSerialization.data(withJSONObject: ["audio_path": audioURL.path, "mode": mode])
                    request.append(0x0A)
                    try session.stdin.fileHandleForWriting.write(contentsOf: request)
                    if let data = session.readMessage(until: attempt.deadline) {
                        response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    }
                } catch {
                    VTTLogger.log("server request failed", ["error": error.localizedDescription])
                }
            }

            let text = (response?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let error = response?["error"] as? String
            DispatchQueue.main.async {
                guard let self, self.transcriptionAttempt == attempt else { return }
                guard !attempt.hasExpired(), let text else {
                    self.fallback(from: attempt, audioURL: audioURL, mode: mode, stopping: session)
                    return
                }
                if let error, !error.isEmpty {
                    VTTLogger.log("server transcribe error", ["error": error])
                    self.failTranscription("Transcription failed: \(error)")
                    return
                }
                self.serverRestartCount = 0
                self.handleTranscriptionComplete(text: text)
            }
        }
    }

    private func transcribeViaSubprocess(_ audioURL: URL, mode: String, attempt: TranscriptionAttempt) {
        activateAttempt(attempt) { [weak self] in
            self?.timeoutFallback()
        }
        guard let python = venvPythonPath(), let cli = cliScriptPath() else {
            failTranscription("Setup incomplete.")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [cli, "transcribe", "--input", audioURL.path, "--mode", mode]
        configureProcessEnvironment(process)

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            transcribeProcess = process

            collectTranscriptionOutput(from: process, stdout: outPipe, stderr: errPipe) { [weak self] status, output, diagnostics in
                let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let stderr = String(decoding: diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.stoppingFallbacks.removeValue(forKey: ObjectIdentifier(process))
                    guard self.transcriptionAttempt == attempt else { return }
                    guard !attempt.hasExpired() else {
                        self.timeoutFallback()
                        return
                    }
                    guard status == 0 else {
                        VTTLogger.log("subprocess transcribe failed", ["status": status, "stderr": stderr])
                        self.failTranscription("Transcription failed (exit \(status)): \(stderr.isEmpty ? "unknown error" : stderr)")
                        return
                    }
                    self.handleTranscriptionComplete(text: text)
                }
            }
        } catch {
            failTranscription("Transcription failed: \(error.localizedDescription)")
        }
    }

    private func timeoutFallback() {
        VTTLogger.log("transcribe watchdog", ["action": "fallback timeout"])
        if let process = transcribeProcess, process.isRunning {
            stoppingFallbacks[ObjectIdentifier(process)] = process
            terminateWithEscalation(process)
        }
        failTranscription("Transcription timed out")
    }

    private func handleTranscriptionComplete(text: String) {
        let target = pasteTarget
        clearTranscription()
        lastTranscription = text

        if text.isEmpty {
            VTTLogger.log("transcribed chars=0")
            if lastError.isEmpty {
                lastError = "No speech detected or transcription failed"
            }
            state = .idle
            HUDManager.shared.hide()
            return
        }

        VTTLogger.log("transcribed", ["chars": text.count])
        lastError = ""

        // Track history + stats
        totalCharsTranscribed += text.count
        sessionCount += 1
        transcriptionHistory.insert(text, at: 0)
        if transcriptionHistory.count > 5 {
            transcriptionHistory = Array(transcriptionHistory.prefix(5))
        }

        // Hide HUD before paste so the floating panel does not compete for focus.
        HUDManager.shared.hide()

        let pasteManager = PasteManager.shared
        let wantsPaste = outputMode == "paste"
        let result = wantsPaste ? pasteManager.paste(text: text, target: target) : .notPasted
        var notice: NotificationManager.TranscriptionCompletion = .complete
        if result == .notPasted {
            if pasteManager.setClipboard(text: text) {
                notice = .copiedToClipboard
                if wantsPaste { lastError = "Paste unavailable \u{2014} text copied to clipboard" }
            } else {
                lastError = "Could not copy text to the clipboard"
            }
        }

        accessibilityGranted = pasteManager.isAccessibilityTrusted()

        if soundEnabled { SoundManager.shared.playDone() }
        if notificationsEnabled {
            NotificationManager.shared.sendTranscriptionComplete(notice)
        }

        state = .idle
        if result == .inserted { HUDManager.shared.showPasted(chars: text.count) }
    }

    func quitCleanup() {
        guard !isQuitting else { return }
        isQuitting = true
        stopWatchdogWorkItem?.cancel()
        transcribeWatchdogWorkItem?.cancel()
        transcriptionAttempt = nil
        server?.buffer.close()

        let processes = [recordProcess, transcribeProcess, server?.process].compactMap { $0 }
            + Array(stoppingFallbacks.values)
        if let recordProcess, recordProcess.isRunning {
            recordProcess.interrupt()
        }
        for process in [transcribeProcess, server?.process].compactMap({ $0 }) where process.isRunning {
            process.terminate()
        }
        let deadline = DispatchTime.now() + .seconds(2)
        while processes.contains(where: \.isRunning), DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        for process in processes where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        for process in processes {
            process.waitUntilExit()
        }

        recordProcess = nil
        clearTranscription()
        if let recordingDirectory {
            try? FileManager.default.removeItem(at: recordingDirectory.url)
        }
        HUDManager.shared.hide()
    }
}
