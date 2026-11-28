import AVFoundation
import Foundation
import Observation
import Speech
import UIKit

@MainActor @Observable
final class JarvisAudio {
    private(set) var status = "Audio idle"
    private(set) var route = "Start audio to check the active route"
    private(set) var preparing = false
    private(set) var listening = false
    private(set) var finishing = false
    private(set) var speaking = false
    var preferBluetoothInput = true

    private let session = AVAudioSession.sharedInstance()
    private let synthesizer = AVSpeechSynthesizer()
    private let events = JarvisAudioEvents()
    private var captureID: UUID?
    private var inputID: String?
    private var lastBluetoothInputID: String?
    private var audioSessionActive = false
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var captureTimer: Task<Void, Never>?
    private var transcript = ""
    private var deliverTranscript: ((String) -> Void)?
    private var activeUtterance: ObjectIdentifier?

    init() {
        events.audio = self
        synthesizer.delegate = events
        synthesizer.usesApplicationAudioSession = true
        let notifications = NotificationCenter.default
        notifications.addObserver(events, selector: #selector(JarvisAudioEvents.routeChanged(_:)),
                                  name: AVAudioSession.routeChangeNotification, object: session)
        notifications.addObserver(events, selector: #selector(JarvisAudioEvents.interrupted(_:)),
                                  name: AVAudioSession.interruptionNotification, object: session)
        notifications.addObserver(events, selector: #selector(JarvisAudioEvents.enteredBackground(_:)),
                                  name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    func startListening(onTranscript: @escaping (String) -> Void) async {
        guard !preparing, !listening, !finishing else { return }
        stopSpeaking()
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
            status = "On-device dictation is unavailable for this device or language. You can type your request."
            return
        }

        let id = UUID()
        let preferBluetooth = preferBluetoothInput
        captureID = id
        preparing = true
        status = "Preparing microphone"

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard captureID == id else { return }
        guard micGranted else {
            endCapture(message: "Microphone permission is off. You can enable it in Settings.")
            return
        }

        let speechGranted = await Self.requestSpeechPermission()
        guard captureID == id else { return }
        guard speechGranted else {
            endCapture(message: "Speech recognition permission is off. You can enable it in Settings.")
            return
        }
        guard recognizer.isAvailable else {
            endCapture(message: "Dictation is unavailable right now. You can type your request.")
            return
        }

        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
            try activateSession()
            let inputs = session.availableInputs ?? []
            let bluetoothInput = session.currentRoute.inputs.first { $0.portType == .bluetoothHFP }
                ?? inputs.first { $0.portType == .bluetoothHFP }
            let phoneInput = inputs.first { $0.portType == .builtInMic }
            if let preferredInput = (preferBluetooth ? bluetoothInput : nil) ?? phoneInput {
                try session.setPreferredInput(preferredInput)
                for _ in 0..<8 where session.currentRoute.inputs.first?.uid != preferredInput.uid {
                    try await Task.sleep(for: .milliseconds(100))
                    guard captureID == id else { return }
                }
                if !preferBluetooth && session.currentRoute.inputs.first?.uid != preferredInput.uid {
                    endCapture(message: "The selected phone microphone is unavailable.")
                    return
                }
            }

            guard let input = session.currentRoute.inputs.first,
                  preferBluetooth || input.portType == .builtInMic else {
                endCapture(message: "No usable microphone route. Choose an input and try again.")
                return
            }
            inputID = input.uid
            lastBluetoothInputID = input.portType == .bluetoothHFP ? input.uid : nil
            refreshRoute()

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                endCapture(message: "The microphone did not provide a usable audio format.")
                return
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            transcript = ""
            deliverTranscript = onTranscript
            self.engine = engine
            self.request = request
            self.recognizer = recognizer
            Self.installMicrophoneTap(inputNode, request: request, format: format)
            engine.prepare()
            try engine.start()
            recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let final = result?.isFinal ?? false
                let errorMessage = error?.localizedDescription
                Task { @MainActor [weak self] in
                    self?.receiveTranscript(text, final: final, errorMessage: errorMessage, id: id)
                }
            }
            preparing = false
            listening = true
            status = "Listening on \(input.portName)"
            captureTimer = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
                guard let self, self.captureID == id else { return }
                self.stopListening()
            }
        } catch {
            guard captureID == id else { return }
            endCapture(message: "Could not start microphone. \(error.localizedDescription)")
        }
    }

    func stopListening() {
        guard let id = captureID else { return }
        guard listening else {
            if preparing { cancelListening() }
            return
        }
        captureTimer?.cancel()
        stopMicrophone()
        finishing = true
        status = "Finishing on-device dictation"
        recognition?.finish()
        captureTimer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.captureID == id else { return }
            self.endCapture(deliver: true, message: "No speech detected")
        }
    }

    func cancelListening() {
        guard captureID != nil else { return }
        endCapture(message: "Audio idle")
    }

    func speak(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        cancelListening()
        stopSpeaking()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try activateSession()
            // Playback uses iOS's selected output, including A2DP. If the last mic was HFP
            // and iOS falls back to its own speaker, try that same hands-free route.
            if preferBluetoothInput, let inputID = lastBluetoothInputID,
               session.currentRoute.outputs.allSatisfy({ $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver }) {
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
                if let input = session.availableInputs?.first(where: { $0.uid == inputID }) {
                    try session.setPreferredInput(input)
                } else {
                    try session.setCategory(.playback, mode: .spokenAudio)
                }
            }
            refreshRoute()
            let utterance = AVSpeechUtterance(string: words)
            activeUtterance = ObjectIdentifier(utterance)
            speaking = true
            status = "Speaking through \(session.currentRoute.outputs.first?.portName ?? "the selected output")"
            synthesizer.speak(utterance)
        } catch {
            deactivateSession()
            status = "Could not play audio. \(error.localizedDescription)"
        }
    }

    func stopSpeaking() {
        guard speaking else { return }
        activeUtterance = nil
        speaking = false
        synthesizer.stopSpeaking(at: .immediate)
        deactivateSession()
        status = "Audio idle"
    }

    fileprivate func speechEnded(_ utterance: ObjectIdentifier) {
        guard activeUtterance == utterance else { return }
        activeUtterance = nil
        speaking = false
        deactivateSession()
        status = "Audio idle"
    }

    fileprivate func handleRouteChange(reason: UInt) {
        refreshRoute()
        if listening, session.currentRoute.inputs.first?.uid != inputID {
            endCapture(message: "The microphone route changed. Tap the microphone to start again.")
        }
        if speaking, reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            stopSpeaking()
            status = "Audio output disconnected. Playback stopped."
        }
    }

    fileprivate func pauseForInterruption(_ message: String) {
        guard captureID != nil || speaking else { return }
        cancelListening()
        stopSpeaking()
        status = message
    }

    private func receiveTranscript(_ text: String?, final: Bool, errorMessage: String?, id: UUID) {
        guard captureID == id else { return }
        if let text, !text.isEmpty { transcript = text }
        if final || errorMessage != nil {
            endCapture(deliver: true, message: errorMessage.map { "Dictation ended. \($0)" } ?? "No speech detected")
        }
    }

    private func endCapture(deliver: Bool = false, message: String) {
        captureID = nil
        preparing = false
        finishing = false
        captureTimer?.cancel()
        captureTimer = nil
        stopMicrophone()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        inputID = nil
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let callback = deliverTranscript
        transcript = ""
        deliverTranscript = nil
        if deliver, !text.isEmpty {
            status = "Dictation ready"
            callback?(text)
        } else {
            status = message
        }
    }

    private func stopMicrophone() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        request?.endAudio()
        request = nil
        listening = false
        deactivateSession()
    }

    private func activateSession() throws {
        try session.setActive(true)
        audioSessionActive = true
    }

    private func deactivateSession() {
        guard audioSessionActive else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        audioSessionActive = false
    }

    private func refreshRoute() {
        let inputs = session.currentRoute.inputs.map(\.portName).joined(separator: ", ")
        let outputs = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        route = "Input: \(inputs.isEmpty ? "none" : inputs) • Output: \(outputs.isEmpty ? "none" : outputs)"
    }

    private static func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private nonisolated static func installMicrophoneTap(_ inputNode: AVAudioInputNode,
                                                         request: SFSpeechAudioBufferRecognitionRequest,
                                                         format: AVAudioFormat) {
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }
}

@MainActor
private final class JarvisAudioEvents: NSObject, AVSpeechSynthesizerDelegate {
    weak var audio: JarvisAudio?

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        forwardSpeechEnd(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        forwardSpeechEnd(ObjectIdentifier(utterance))
    }

    private nonisolated func forwardSpeechEnd(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in self?.audio?.speechEnded(id) }
    }

    @objc nonisolated func routeChanged(_ notification: Notification) {
        guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
        Task { @MainActor [weak self] in self?.audio?.handleRouteChange(reason: reason) }
    }

    @objc nonisolated func interrupted(_ notification: Notification) {
        guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              type == AVAudioSession.InterruptionType.began.rawValue else { return }
        Task { @MainActor [weak self] in self?.audio?.pauseForInterruption("Audio interrupted. Start again when ready.") }
    }

    @objc nonisolated func enteredBackground(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.audio?.pauseForInterruption("Audio stopped in the background.") }
    }
}
