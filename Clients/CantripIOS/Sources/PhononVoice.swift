import AVFoundation
import CryptoKit
import FluidAudio
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reads replies aloud with Phonon 31M (Gradium, Apache-2.0) on the Neural Engine and CPU: an opt-in
/// alternative to `AVSpeechSynthesizer`. docs/reply-voice-evaluation.md has the comparison behind it.
///
/// Same streamed-reply contract as `QwenVoiceEngine` (`beginReply` → `enqueue` per chunk →
/// `finishReply`, `$speaking` false once everything is spoken), but audio arrives in 80 ms frames, so
/// the first words play while the rest of the sentence is still being made. If the model fails, the
/// text it hasn't spoken waits in `takeUnspoken()` for `VoiceController` to give to the system voice.
@MainActor
final class PhononVoiceEngine: ObservableObject {
    static let shared = PhononVoiceEngine()
    static let engineID = "phonon"

    /// Stock voices of the model. Both misread no more of the evaluation set than the system voice.
    struct Voice: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let blurb: String
    }
    static let voices = [
        Voice(id: "en_us_Juniper", name: "Juniper", blurb: "Warm and cheerful, American"),
        Voice(id: "en_us_Harper", name: "Harper", blurb: "Clear and confident, American"),
    ]
    static var selectedVoice: Voice {
        let id = UserDefaults.standard.string(forKey: "hermes.phononVoice")
        return voices.first { $0.id == id } ?? voices[0]
    }

    enum ModelState: Equatable {
        case idle
        case downloading(Double)     // 0...1
        /// Downloaded; the first load compiles the model for this device's Neural Engine.
        case preparing
        case ready
        case failed(String)
    }
    @Published private(set) var model: ModelState
    @Published private(set) var speaking = false
    /// Why the voice stopped working since launch. Replies use the system voice until it is cleared.
    @Published private(set) var failure: String?

    /// Familiar compiles this file too and keeps the voices it has, whatever is saved on the device.
    nonisolated static func isOffered(bundleID: String?) -> Bool {
        bundleID?.hasPrefix(CantripNotifications.familiarTopic) != true
    }
    static var isOffered: Bool { isOffered(bundleID: Bundle.main.bundleIdentifier) }

    /// Whether the next reply is spoken by this engine: chosen in Settings, on disk and working.
    var routeActive: Bool {
        isOffered && model == .ready && failure == nil
            && UserDefaults.standard.string(forKey: "hermes.voiceEngine") == Self.engineID
    }

    private let isOffered: Bool
    private let synth: PhononSynth
    private let output: any ReplyAudioOutput
    private let files: PhononModelFiles
    private var downloadTask: Task<Void, Never>?

    // One reply at a time. `generation` moves on with every reply and stop, so late frames and
    // playback callbacks of an interrupted reply change nothing.
    private var generation = 0
    private var reply: Task<Void, Never>?
    private var texts: AsyncStream<String>.Continuation?
    private var enqueued: [String] = []
    private var heardIndex = 0           // the text the newest frame belongs to
    private var buffered: [[Float]] = [] // frames held back until playback starts
    private var playbackStarted = false
    private var scheduled = 0
    private var synthesisDone = true
    private var replyDone = true
    private var unspoken: [String] = []
    private var ownsPreviewSession = false

    /// Audio held before the first sound (80 ms each), so a slow start doesn't stutter.
    static let prerollFrames = 3

    init(synth: PhononSynth = .live, output: (any ReplyAudioOutput)? = nil,
         files: PhononModelFiles = .standard, isOffered: Bool = PhononVoiceEngine.isOffered(bundleID: Bundle.main.bundleIdentifier)) {
        self.synth = synth
        self.output = output ?? ReplyAudioPlayer()
        self.files = files
        self.isOffered = isOffered
        model = isOffered && files.isComplete ? .ready : .idle
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.speaking else { return }
                await self.synth.unload()
            }
        }
        #endif
    }

    // MARK: - Streamed reply

    func beginReply() {
        reset()
        replyDone = false
        let synth = synth, directory = files.directory
        Task { try? await synth.prepare(directory) }   // ready before the first sentence arrives
    }

    func enqueue(_ text: String) {
        let clean = Self.sanitizeForSpeech(text)
        guard !clean.isEmpty else { return }
        if failure != nil {
            unspoken.append(clean)
            return
        }
        speaking = true
        enqueued.append(clean)
        if texts == nil { startSynthesis() }
        texts?.yield(clean)
    }

    func finishReply() {
        replyDone = true
        texts?.finish()
        checkIdle()
    }

    /// Barge-in: drop everything queued, silence playback, cancel the model's work.
    func stop() {
        reset()
        speaking = false
        endPreviewSession()
    }

    /// Text the model couldn't speak, once. `speaking` has gone false by then.
    func takeUnspoken() -> [String] {
        defer { unspoken = [] }
        return unspoken
    }

    /// A short sample of the selected voice, for Settings.
    func preview() {
        stop()
        failure = nil
        #if os(iOS)
        // Heard with the ring switch on silent, like a reply is.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        ownsPreviewSession = true
        #endif
        beginReply()
        enqueue("Hey, this is how I'll sound.")
        finishReply()
    }

    /// Only what can't be said is removed; the reply on screen keeps its text.
    nonisolated static func sanitizeForSpeech(_ text: String) -> String {
        var t = String(text.unicodeScalars.filter { s in
            !((0x1F000...0x1FFFF).contains(s.value)      // emoji and pictographs
              || (0x2190...0x2BFF).contains(s.value)     // arrows, dingbats, symbols
              || s.value == 0xFE0F || s.value == 0x200D) // variation selector, joiner
        })
        t = t.replacingOccurrences(of: "\u{2019}", with: "'")
        t = t.replacingOccurrences(of: "|", with: " ")
        t = t.replacingOccurrences(of: #"[-_*=~·•]{3,}"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.rangeOfCharacter(from: .alphanumerics) == nil ? "" : t
    }

    private func reset() {
        generation += 1
        texts?.finish()
        texts = nil
        reply?.cancel()
        reply = nil
        output.stop()
        enqueued = []
        heardIndex = 0
        buffered = []
        playbackStarted = false
        scheduled = 0
        synthesisDone = true
        replyDone = true
        unspoken = []
    }

    private func startSynthesis() {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        texts = continuation
        synthesisDone = false
        let gen = generation, synth = synth, directory = files.directory, voice = Self.selectedVoice.id
        reply = Task { [weak self] in
            var failed: String?
            do {
                try await synth.speak(directory, voice, stream) { [weak self] samples, index in
                    self?.receive(samples, index: index, gen: gen)
                }
            } catch {
                failed = error.localizedDescription
            }
            self?.synthesisEnded(failed: failed, gen: gen)
        }
    }

    private func receive(_ samples: [Float], index: Int, gen: Int) {
        guard gen == generation, !samples.isEmpty else { return }
        heardIndex = index
        if playbackStarted {
            schedule(samples)
        } else {
            buffered.append(samples)
            if buffered.count >= Self.prerollFrames { startPlayback() }
        }
    }

    private func startPlayback() {
        playbackStarted = true
        let held = buffered
        buffered = []
        held.forEach(schedule)
    }

    private func schedule(_ samples: [Float]) {
        let gen = generation
        let accepted = output.play(samples) { [weak self] in
            guard let self, gen == self.generation else { return }
            self.scheduled = max(0, self.scheduled - 1)
            self.checkIdle()
        }
        if accepted { scheduled += 1 }
    }

    private func synthesisEnded(failed: String?, gen: Int) {
        guard gen == generation else { return }
        if !playbackStarted { startPlayback() }
        synthesisDone = true
        texts = nil
        if let failed {
            failure = failed
            // From the last text that was heard, in full: hearing a sentence twice is better than
            // losing the end of it.
            unspoken = Array(enqueued.dropFirst(heardIndex))
        }
        checkIdle()
    }

    /// Everything played and nothing more is coming, or the system voice has to take over.
    private func checkIdle() {
        guard speaking, synthesisDone, scheduled == 0, replyDone || failure != nil else { return }
        // The playback engine stops before anyone turns the audio session back to the microphone.
        output.stop()
        speaking = false
        endPreviewSession()
    }

    private func endPreviewSession() {
        guard ownsPreviewSession else { return }
        ownsPreviewSession = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: - Model on disk

    var modelSizeBytes: Int64 { PhononModelFiles.totalBytes }

    /// Only ever called from the button in Settings: nothing downloads by itself.
    func downloadModel() {
        guard isOffered, downloadTask == nil else { return }
        failure = nil
        model = .downloading(0)
        let files = files, synth = synth
        downloadTask = Task {
            do {
                try await files.download { [weak self] fraction in
                    Task { @MainActor in
                        if case .downloading = self?.model { self?.model = .downloading(fraction) }
                    }
                }
                try Task.checkCancellation()
                model = .preparing
                try await synth.prepare(files.directory)
                try Task.checkCancellation()
                try files.markComplete()
                model = .ready
            } catch {
                model = Task.isCancelled || error is CancellationError ? .idle : .failed(error.localizedDescription)
            }
            downloadTask = nil
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func deleteModel() {
        downloadTask?.cancel()
        stop()
        files.remove()
        model = .idle
        failure = nil
        let synth = synth
        Task { await synth.unload() }
    }
}

// MARK: - Synthesis

/// The model behind the engine. Tests pass their own.
struct PhononSynth: Sendable {
    /// Loads the model. Does nothing when it is loaded.
    var prepare: @Sendable (_ directory: URL) async throws -> Void
    /// Speaks each text in order, and returns when `texts` has ended and every frame was delivered.
    /// `onFrame` gets 24 kHz mono samples and which text (from 0) they belong to.
    var speak: @Sendable (_ directory: URL, _ voice: String, _ texts: AsyncStream<String>,
                          _ onFrame: @escaping @MainActor ([Float], Int) -> Void) async throws -> Void
    var unload: @Sendable () async -> Void

    static let live: PhononSynth = {
        let loader = PhononModelLoader()
        return PhononSynth(
            prepare: { _ = try await loader.manager(in: $0) },
            speak: { directory, voice, texts, onFrame in
                let session = try await loader.manager(in: directory)
                    .makeSession(voice: voice, temperature: temperature)
                let feed = Task {
                    for await text in texts { session.enqueue(text) }
                    session.finish()
                }
                defer { feed.cancel() }
                try await withTaskCancellationHandler {
                    for try await frame in session.frames { await onFrame(frame.samples, frame.utteranceIndex ?? 0) }
                } onCancel: {
                    Task { await session.cancel() }
                }
            },
            unload: { await loader.unload() })
    }()

    /// Lower than the model's own 0.8, which misread a word now and then in the evaluation.
    static let temperature: Float = 0.4
}

private actor PhononModelLoader {
    private var loading: Task<PocketTtsSmallManager, Error>?

    func manager(in directory: URL) async throws -> PocketTtsSmallManager {
        if let loading { return try await loading.value }
        let task = Task {
            let manager = PocketTtsSmallManager(model: .phonon31m)
            try await manager.load(from: directory)
            return manager
        }
        loading = task
        do {
            return try await task.value
        } catch {
            if loading == task { loading = nil }   // the next reply may try again
            throw error
        }
    }

    func unload() { loading = nil }
}

// MARK: - Playback

/// Where the engine sends its audio. `play` says whether the samples were queued; `done` runs on the
/// main actor once they were heard, and never after `stop`.
@MainActor
protocol ReplyAudioOutput: AnyObject {
    func play(_ samples: [Float], done: @escaping @MainActor () -> Void) -> Bool
    func stop()
}

@MainActor
final class ReplyAudioPlayer: ReplyAudioOutput {
    private var engine: AVAudioEngine?
    private lazy var player = AVAudioPlayerNode()
    private var observer: NSObjectProtocol?
    private var waiting: [Int: @MainActor () -> Void] = [:]
    private var nextID = 0
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000,
                                              channels: 1, interleaved: false)!

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func play(_ samples: [Float], done: @escaping @MainActor () -> Void) -> Bool {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        // AVAudioPlayerNode raises an exception Swift can't catch if it is touched while its engine
        // is stopped, and the engine stops itself when the audio session changes.
        guard let engine = try? runningEngine(), engine.isRunning else { return false }
        let id = nextID
        nextID += 1
        waiting[id] = done
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.finish(id) }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    func stop() {
        waiting = [:]
        guard let engine, engine.isRunning else { return }
        player.stop()
        engine.stop()
    }

    private func finish(_ id: Int) { waiting.removeValue(forKey: id)?() }

    private func runningEngine() throws -> AVAudioEngine {
        let engine: AVAudioEngine
        if let current = self.engine {
            engine = current
        } else {
            engine = AVAudioEngine()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: Self.format)
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                // A route change (headphones, a call) stopped the engine: what was queued won't play.
                Task { @MainActor in
                    guard let self, self.engine?.isRunning == false else { return }
                    let lost = self.waiting.values
                    self.waiting = [:]
                    lost.forEach { $0() }
                }
            }
            self.engine = engine
        }
        if !engine.isRunning { try engine.start() }
        return engine
    }
}

// MARK: - Download

/// The model's files: which ones, where they are kept, and their download.
struct PhononModelFiles: Sendable {
    struct File: Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
        init(_ path: String, _ bytes: Int64, _ sha256: String) {
            self.path = path
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    /// Pinned: the files are checked against the digests below, so a change upstream can't reach the app.
    static let source = URL(string: "https://huggingface.co/FluidInference/pocket-tts-coreml/resolve/c2e998e269e4d4b51f74061faddb8450cd8f9a9a/phonon/phonon-31m-en/")!
    static let all: [File] = [
        .init("arch.json", 811, "15f402005db3f2cf2274cfa6173c3661ee906111b2a7722d967af30e188e32d8"),
        .init("pocket_state.json", 2918, "9675b15fd9d221ea935df8f9ed60698735e14a5855693c65de2a125efab3b62c"),
        .init("pocket_state.mlmodelc/model.mil", 744313, "70df3c50476ba5c9526bfc3e5a9f8a2d2912652bb8d4a41f91904f45a1d23070"),
        .init("pocket_state.mlmodelc/coremldata.bin", 4771, "10091f1e21e7be6ad7be9f7509697b8ff075cdce3806f2eef3f582f5d45556c2"),
        .init("mimi_decoder.mlmodelc/model.mil", 95070, "f6ca7ee07fe0cacb6fea7558a1f5c8b10ed80e8e94f965585946326f731db830"),
        .init("mimi_decoder.mlmodelc/coremldata.bin", 1852, "89525846d461c4dbc7a593c9719bfee18a7284b8d11f464d8860f37199dc875a"),
        .init("pocket_state.mlmodelc/weights/weight.bin", 79068864, "cbe7fe8d1843021a9ad2995fda682ef85f949290ef65a58b8976b2c2e2a64502"),
        .init("pocket_state.mlmodelc/analytics/coremldata.bin", 243, "931c1ec027815fbcfd55c4757a3d21c3c46ad12586a366ec24b16ed64e8439ef"),
        .init("mimi_decoder.mlmodelc/weights/weight.bin", 44897216, "fc998dd13becc51a05e74b2f7efd4bc0f05defafdc6baefe0a424ee6f7427e5a"),
        .init("mimi_decoder.mlmodelc/analytics/coremldata.bin", 243, "12f9e3aea28056a789b9a35c7ffcb6eeb53a607d8358998c1d25a41fdc49ee17"),
        .init("constants_bin/bos_emb.bin", 128, "1010476e005ac8b08a2fb3d73d853327148d818ec09e4df99611840233081fac"),
        .init("constants_bin/input_bias.bin", 2048, "413a43837805c4c2aecb37743799c7773b21a7decd9edd5d3c065600846a3871"),
        .init("constants_bin/speaker_proj_weight.bin", 1048576, "0f5d6b5433ce622fcb9b93885c5cab82ba1537ef6cea60de56a811f2b6f1c79c"),
        .init("constants_bin/text_embed_table.bin", 8194048, "4a41cf481b98ddad78ec6f50dda7eca2a5033ea75cd1fa54d7381231d65818e7"),
        .init("constants_bin/tokenizer.model", 65045, "82e4572006d64d483317074c22c368e87779640b6f3a9dcd07b7caae32b030ce"),
        .init("voices/en_us_Juniper.safetensors", 256208, "c79e69a6f8228c6e31dd5ae9e573a79ab23abfc0d9140f62e57e123f10a41822"),
        .init("voices/en_us_Harper.safetensors", 256208, "44bbecc069b7c1872ba548ceddde8064ff674feed9989313191449fce72d2a08"),
    ]
    static let totalBytes = all.reduce(Int64(0)) { $0 + $1.bytes }

    static let standard = PhononModelFiles(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhononVoice/c2e998e2", isDirectory: true))

    let directory: URL
    var files: [File] = all
    var fetch: @Sendable (URL, @escaping @Sendable (Int64) -> Void) async throws -> URL = { url, written in
        let (file, response) = try await URLSession.shared.download(from: url, delegate: PhononDownloadProgress(written))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.badServerResponse)
        }
        return file
    }

    private var marker: URL { directory.appendingPathComponent(".complete") }
    var isComplete: Bool { FileManager.default.fileExists(atPath: marker.path) }
    /// Written last, after the model loaded once: half a download never counts.
    func markComplete() throws { try Data().write(to: marker) }
    func remove() { try? FileManager.default.removeItem(at: directory) }

    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)

        let total = Double(max(1, files.reduce(Int64(0)) { $0 + $1.bytes }))
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(file.path)
            if !Self.matches(destination, file) {   // a file from an earlier try is kept
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let base = done
                let temporary = try await fetch(Self.source.appendingPathComponent(file.path)) { written in
                    progress(Double(base + written) / total)
                }
                guard Self.matches(temporary, file) else {
                    try? manager.removeItem(at: temporary)
                    throw PhononVoiceError.damagedDownload
                }
                try? manager.removeItem(at: destination)
                try manager.moveItem(at: temporary, to: destination)
            }
            done += file.bytes
            progress(Double(done) / total)
        }
    }

    private static func matches(_ url: URL, _ file: File) -> Bool {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64,
              size == file.bytes, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == file.sha256
    }
}

private final class PhononDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let written: @Sendable (Int64) -> Void
    init(_ written: @escaping @Sendable (Int64) -> Void) { self.written = written }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) { written(totalBytesWritten) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

enum PhononVoiceError: LocalizedError {
    case damagedDownload
    var errorDescription: String? { "The download didn't arrive intact. Try again." }
}
