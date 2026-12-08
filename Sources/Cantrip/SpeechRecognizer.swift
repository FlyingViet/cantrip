import Foundation
import AVFoundation
import Speech

/// Live microphone transcription using Apple's on-device speech recognition.
final class SpeechRecognizer: ObservableObject {
    @Published var isRecording = false
    @Published var transcript = ""
    @Published var errorMessage: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var generation = UUID()
    private var isRequestingAuthorization = false
    private var hasAttemptedSpeechPrompt = false
    private var hasAttemptedMicPrompt = false

    private static var isAutomatedLaunch: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["CI"] == "true"
            || env["GITHUB_ACTIONS"] == "true"
            || env["CANTRIP_HEADLESS"] == "1"
            || env["CANTRIP_DISABLE_MIC_PROMPTS"] == "1"
            || NSClassFromString("XCTestCase") != nil {
            return true
        }
        return ProcessInfo.processInfo.arguments.contains { arg in
            arg.hasPrefix("-CantripUITest") || arg.hasPrefix("-DirectLocalQA")
        }
    }

    func start(requireOnDevice: Bool = false) {
        generation = UUID()
        let generation = generation
        errorMessage = nil
        transcript = ""
        guard !isRequestingAuthorization else { return }

        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            continueAfterSpeechAuthorization(requireOnDevice: requireOnDevice, generation: generation)
        case .notDetermined:
            guard !hasAttemptedSpeechPrompt, !Self.isAutomatedLaunch else {
                MacAttention.report(.speechRecognition)
                errorMessage = "Speech recognition not authorized (System Settings → Privacy)."
                return
            }
            hasAttemptedSpeechPrompt = true
            isRequestingAuthorization = true
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRequestingAuthorization = false
                    guard self.generation == generation else { return }
                    guard status == .authorized else {
                        MacAttention.report(.speechRecognition)
                        self.errorMessage = "Speech recognition not authorized (System Settings → Privacy)."
                        return
                    }
                    self.continueAfterSpeechAuthorization(requireOnDevice: requireOnDevice, generation: generation)
                }
            }
        case .denied, .restricted:
            MacAttention.report(.speechRecognition)
            errorMessage = "Speech recognition not authorized (System Settings → Privacy)."
        @unknown default:
            MacAttention.report(.speechRecognition)
            errorMessage = "Speech recognition not authorized (System Settings → Privacy)."
        }
    }

    private func continueAfterSpeechAuthorization(requireOnDevice: Bool, generation: UUID) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginSession(requireOnDevice: requireOnDevice, generation: generation)
        case .notDetermined:
            guard !hasAttemptedMicPrompt, !Self.isAutomatedLaunch else {
                MacAttention.report(.microphone)
                errorMessage = "Microphone access denied (System Settings → Privacy)."
                return
            }
            hasAttemptedMicPrompt = true
            isRequestingAuthorization = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRequestingAuthorization = false
                    guard self.generation == generation else { return }
                    guard granted else {
                        MacAttention.report(.microphone)
                        self.errorMessage = "Microphone access denied (System Settings → Privacy)."
                        return
                    }
                    self.beginSession(requireOnDevice: requireOnDevice, generation: generation)
                }
            }
        case .denied, .restricted:
            MacAttention.report(.microphone)
            errorMessage = "Microphone access denied (System Settings → Privacy)."
        @unknown default:
            MacAttention.report(.microphone)
            errorMessage = "Microphone access denied (System Settings → Privacy)."
        }
    }

    private func beginSession(requireOnDevice: Bool, generation: UUID) {
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognizer unavailable."
            return
        }
        guard !requireOnDevice || recognizer.supportsOnDeviceRecognition else {
            errorMessage = "Private Local requires on-device dictation, which is unavailable. Type your message instead."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.request = request

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            errorMessage = "Audio engine failed: \(error.localizedDescription)"
            return
        }

        isRecording = true
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard self?.generation == generation else { return }
                if let result {
                    self?.transcript = result.bestTranscription.formattedString
                }
                if error != nil || (result?.isFinal ?? false) {
                    self?.stop()
                }
            }
        }
    }

    func stop() {
        generation = UUID()
        guard isRecording || audioEngine.isRunning else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        isRecording = false
    }
}
