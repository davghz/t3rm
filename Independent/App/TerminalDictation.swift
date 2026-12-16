import AVFoundation
import Speech
import UIKit

@MainActor
protocol TerminalDictating: AnyObject {
    var isListening: Bool { get }
    var onListeningChanged: (() -> Void)? { get set }
    func start(in presenter: UIViewController, onHypothesis: @escaping (String) -> Void,
               onFinal: @escaping (String) -> Void, onCancel: @escaping () -> Void)
    func stop()
    func cancel()
}

protocol TerminalDictationInput: AnyObject {
    func start(request: SFSpeechAudioBufferRecognitionRequest) throws
    func stop()
}

@MainActor
final class TerminalDictation: NSObject, TerminalDictating {
    private enum Phase { case idle, permission, recording, finishing }

    private static weak var owner: TerminalDictation?
    private var phase: Phase = .idle
    private weak var presenter: UIViewController?
    private var generation = 0
    private var onHypothesis: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?
    private var onCancel: (() -> Void)?
    private var lastWords = ""
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let makeInput: () -> TerminalDictationInput
    private var capture: TerminalDictationInput?
    private var finalTimeout: DispatchWorkItem?
    var onListeningChanged: (() -> Void)?
    var isListening: Bool { phase != .idle }

    override init() {
        makeInput = { Capture() }
        super.init()
    }

    init(makeInput: @escaping () -> TerminalDictationInput) {
        self.makeInput = makeInput
        super.init()
    }

    // Capture owns exactly one input tap and releases its audio session before a
    // final result is returned, including when recognition is still finishing.
    private final class Capture: TerminalDictationInput {
        let engine = AVAudioEngine()
        private var active = false
        private var tapped = false

        func start(request: SFSpeechAudioBufferRecognitionRequest) throws {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            active = true
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw NSError(domain: "TerminalDictation", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: NSLocalizedString("No microphone is available.", comment: "")
                ])
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                request.append(buffer)
            }
            tapped = true
            engine.prepare()
            try engine.start()
        }

        func stop() {
            if engine.isRunning { engine.stop() }
            if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
            if active {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                active = false
            }
        }

        deinit { stop() }
    }

    func start(in presenter: UIViewController, onHypothesis: @escaping (String) -> Void,
               onFinal: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        guard phase == .idle, let window = presenter.viewIfLoaded?.window,
              UIApplication.shared.applicationState == .active else { onCancel(); return }
        self.presenter = presenter
        // A single device microphone is shared by all windows in this application.
        #if T3RM_SANDBOX
        let liveVoice = false
        #else
        let liveVoice = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.contains { CodexVoiceLink.state(in: $0) != 0 }
        #endif
        guard Self.owner == nil, !liveVoice else {
            onCancel()
            showError(NSLocalizedString("Another dictation or voice session is using the microphone.", comment: ""))
            return
        }
        Self.owner = self
        generation += 1
        let id = generation
        self.onHypothesis = onHypothesis
        self.onFinal = onFinal
        self.onCancel = onCancel
        phase = .permission
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(background(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(background(_:)), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        if let scene = window.windowScene {
            center.addObserver(self, selector: #selector(background(_:)), name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(background(_:)), name: UIScene.didDisconnectNotification, object: scene)
        }
        center.addObserver(self, selector: #selector(liveVoiceChanged(_:)), name: Notification.Name("CodexVoiceStateDidChange"), object: nil)
        center.addObserver(self, selector: #selector(interruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        onListeningChanged?()
        guard generation == id else { return }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self = self, self.generation == id else { return }
                guard status == .authorized else {
                    self.fail(NSLocalizedString("Speech recognition is unavailable or disabled for this terminal. Check Speech Recognition in Settings.", comment: ""))
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] allowed in
                    DispatchQueue.main.async {
                        guard let self = self, self.generation == id else { return }
                        guard allowed else {
                            self.fail(NSLocalizedString("Allow microphone access for this terminal in Settings to use dictation.", comment: ""))
                            return
                        }
                        self.beginRecording(id)
                    }
                }
            }
        }
    }

    private func beginRecording(_ id: Int) {
        guard presenter?.viewIfLoaded?.window != nil, UIApplication.shared.applicationState != .background else {
            cancel()
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable else {
            fail(NSLocalizedString("Speech recognition is unavailable for the current language.", comment: ""))
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.taskHint = .dictation
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request
        self.recognizer = recognizer
        let capture = makeInput()
        self.capture = capture
        do {
            try capture.start(request: request)
        } catch {
            fail(error.localizedDescription)
            return
        }
        phase = .recording
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, self.generation == id else { return }
                if let result = result {
                    let words = result.bestTranscription.formattedString
                    if words != self.lastWords {
                        self.lastWords = words
                        self.onHypothesis?(words)
                        // Applying a hypothesis may change the selected pane or cancel dictation.
                        guard self.generation == id else { return }
                    }
                    if result.isFinal { self.finish(); return }
                }
                if let error = error {
                    if self.phase == .finishing { self.finish() }
                    else { self.fail(error.localizedDescription) }
                }
            }
        }
    }

    func stop() {
        if phase == .permission { cancel(); return }
        guard phase == .recording else { return }
        phase = .finishing
        capture?.stop()
        request?.endAudio()
        // A recognizer may produce only partial results when its service goes away.
        let id = generation
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.generation == id else { return }
            self.finish()
        }
        finalTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    func cancel() {
        guard phase != .idle else { return }
        let callback = onCancel
        releaseSession()
        callback?()
    }

    private func releaseSession() {
        let wasFinishing = phase == .finishing
        generation += 1
        phase = .idle
        finalTimeout?.cancel()
        finalTimeout = nil
        NotificationCenter.default.removeObserver(self)
        capture?.stop()
        capture = nil
        if !wasFinishing { request?.endAudio() }
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        lastWords = ""
        onHypothesis = nil
        onFinal = nil
        onCancel = nil
        if Self.owner === self { Self.owner = nil }
        onListeningChanged?()
    }

    private func finish() {
        let words = lastWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { cancel(); return }
        let settled = onFinal
        releaseSession()
        settled?(words)
    }

    private func fail(_ message: String) {
        cancel()
        showError(message)
    }

    private func showError(_ message: String) {
        guard var host = presenter, host.viewIfLoaded?.window != nil,
              UIApplication.shared.applicationState != .background else { return }
        while let next = host.presentedViewController { host = next }
        let alert = UIAlertController(title: NSLocalizedString("Dictation", comment: ""),
                                      message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default))
        host.present(alert, animated: true)
    }

    @objc private func background(_ notification: Notification) { cancel() }

    @objc private func liveVoiceChanged(_ notification: Notification) {
        if (notification.userInfo?["state"] as? NSNumber)?.intValue ?? 0 > 0 { cancel() }
    }

    @objc nonisolated private func interruption(_ notification: Notification) {
        guard (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ==
                AVAudioSession.InterruptionType.began.rawValue else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.phase == .recording else { return }
            self.fail(NSLocalizedString("Dictation was interrupted. Tap the microphone to try again.", comment: ""))
        }
    }
}
