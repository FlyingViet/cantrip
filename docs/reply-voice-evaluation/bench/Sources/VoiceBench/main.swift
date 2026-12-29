import Foundation
import AVFoundation
import FluidAudio
import Qwen3TTS
import MLX

// VoiceBench <engine> <sentences.json> <model dir> <out dir> [voice] [rounds]
struct Item: Decodable { let id: String; let kind: String; let sentences: [String] }
struct SetFile: Decodable { let warmup: String; let scored: [Item]; let names: [Item] }

func footprint() -> (now: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak)))
}
/// GPU time the driver has charged to this process (ioreg; task_info reads 0 on this OS).
func gpuSeconds() -> Double {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
    p.arguments = ["-r", "-c", "AGXDeviceUserClient", "-l", "-w0"]; p.standardOutput = pipe
    try! p.run(); let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    var total = 0.0, usage = 0.0
    for line in String(decoding: d, as: UTF8.self).split(separator: "\n") {
        if line.contains("\"AppUsage\"") {
            usage = line.components(separatedBy: "accumulatedGPUTime\"=").dropFirst().reduce(0) { $0 + (Double($1.prefix { $0.isNumber }) ?? 0) }
        } else if line.contains("IOUserClientCreator"), line.contains("pid \(getpid()),") { total += usage; usage = 0 }
        else if line.contains("IOUserClientCreator") { usage = 0 }
    }
    return total / 1e9
}
func neuralPeak() -> Double {
    var r = rusage_info_v6()
    _ = withUnsafeMutablePointer(to: &r) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) } }
    return Double(r.ri_lifetime_max_neural_footprint) / 1e6
}
func cpuSeconds() -> Double {
    var r = rusage(); getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6
}
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// Speaks sentences in order; calls `out` with each piece of audio as soon as it could be played.
protocol Engine { func load() async throws; func speak(_ s: [String], out: ([Float]) -> Void) async throws }

final class SystemEngine: Engine {
    let synth = AVSpeechSynthesizer(); let voice: AVSpeechSynthesisVoice
    var rate = 22050.0
    init(_ id: String) { voice = AVSpeechSynthesisVoice(identifier: id)! }
    func load() async throws { print("voice \(voice.name) quality \(voice.quality.rawValue)") }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        for t in s {
            let (stream, c) = AsyncStream.makeStream(of: [Float].self)
            let u = AVSpeechUtterance(string: t); u.voice = voice
            synth.write(u) { buf in
                guard let b = buf as? AVAudioPCMBuffer else { return }
                if b.frameLength == 0 { c.finish(); return }
                self.rate = b.format.sampleRate
                let n = Int(b.frameLength)
                if let f = b.floatChannelData { c.yield(Array(UnsafeBufferPointer(start: f[0], count: n))) }
                else if let i = b.int16ChannelData { c.yield((0..<n).map { Float(i[0][$0]) / 32768 }) }
            }
            for await x in stream { out(x) }
        }
    }
}

final class PhononEngine: Engine {
    let m: PocketTtsSmallManager; let dir: URL; let voice: String
    init(_ d: URL, _ v: String) { m = PocketTtsSmallManager(model: .phonon31m, defaultVoice: v); dir = d; voice = v }
    func load() async throws {
        let pack = try await PocketTtsSmallDownloader.ensurePack(.phonon31m, directory: dir)
        print("pack \(pack.path)"); try await m.load(from: pack)
    }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        let session = try await m.makeSession(voice: voice, temperature: ProcessInfo.processInfo.environment["TEMP"].flatMap(Float.init))
        s.forEach { session.enqueue($0) }; session.finish()
        for try await f in session.frames { out(f.samples) }
    }
}
final class PocketEngine: Engine {
    let m: PocketTtsManager
    init(_ d: URL, _ v: String, ane: Bool) { m = PocketTtsManager(defaultVoice: v, directory: d, placement: ane ? .ane : .gpu) }
    func load() async throws { try await m.initialize() }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        let session = try await m.makeSession()
        s.forEach { session.enqueue($0) }; session.finish()
        for try await f in session.frames { out(f.samples) }
    }
}
final class KokoroEngine: Engine {
    let m: KokoroAneManager
    init(_ d: URL, _ v: String) { m = KokoroAneManager(defaultVoice: v, directory: d, version: .v3) }
    func load() async throws { try await m.initialize() }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        for t in s { out(try await m.synthesizeDetailed(text: t).samples) }
    }
}
final class ChatterboxEngine: Engine {
    let m = ChatterboxNanoManager()
    func load() async throws { try await m.initialize() }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        for t in s { out(try await m.synthesize(text: t).samples) }
    }
}
/// The app's own path: Clients/CantripIOS/Sources/QwenVoice.swift (merging, temperatures, re-rolls).
final class QwenEngine: Engine {
    let dir: URL; var model: Qwen3TTSModel!; var rolls = 0
    init(_ d: URL) { dir = d }
    func load() async throws {
        MLX.GPU.set(cacheLimit: 32 * 1024 * 1024)
        model = try await Qwen3TTSModel.fromPretrained(dir.path)
    }
    static func score(_ s: [Float], _ chars: Int) -> Double {
        if s.isEmpty { return .infinity }
        guard chars >= 40 else { return 0 }
        let ms = Double(s.count) / 24_000 / Double(chars) * 1000
        return ms < 50 ? (50 - ms) * 2 : ms > 120 ? ms - 120 : 0
    }
    func speak(_ s: [String], out: ([Float]) -> Void) async throws {
        // The first sentence is on its own (it is spoken while the rest arrives); the rest merge.
        var pending = s; var first = true
        while !pending.isEmpty {
            var text = pending.removeFirst()
            while !first, let n = pending.first, text.count + n.count < 150 { pending.removeFirst(); text += " " + n }
            first = false
            var best: [Float] = []; var bestScore = Double.infinity
            for t in [Float(0.6), 0.45, 0.35] {
                rolls += 1
                let a = try model.generateCustomVoice(text: text, speaker: "Serena", language: "english",
                    instruct: "A gentle, warm female voice with a refined British accent, soft tone and crisp, clear articulation. Steady, even intonation; calm, measured delivery; no exaggerated emotion.",
                    temperature: t, topK: 20, topP: 0.9, repetitionPenalty: 1.05, maxTokens: max(64, min(1024, text.count * 2)))
                let r = a.asType(.float32).asArray(Float.self)
                let sc = Self.score(r, text.count)
                if sc < bestScore { best = r; bestScore = sc }
                if sc == 0 { break }
            }
            out(best)
        }
    }
}

func writeWAV(_ s: [Float], rate: Double, to url: URL) throws {
    let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
    let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(max(1, s.count)))!
    b.frameLength = AVAudioFrameCount(s.count)
    s.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
    try file.write(from: b)
}

let a = CommandLine.arguments
if a[1] == "voices" {
    for v in AVSpeechSynthesisVoice.speechVoices() where v.language.hasPrefix("en") { print(v.quality.rawValue, v.identifier) }
    exit(0)
}
setvbuf(stdout, nil, _IONBF, 0)
let set = try JSONDecoder().decode(SetFile.self, from: Data(contentsOf: URL(fileURLWithPath: a[2])))
let dir = URL(fileURLWithPath: a[3]), outDir = URL(fileURLWithPath: a[4])
let voice = a.count > 5 ? a[5] : "", rounds = a.count > 6 ? Int(a[6])! : 3
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let base = footprint()
let engine: Engine
switch a[1] {
case "system": engine = SystemEngine(voice)
case "phonon": engine = PhononEngine(dir, voice)
case "pocket": engine = PocketEngine(dir, voice, ane: false)
case "pocket-ane": engine = PocketEngine(dir, voice, ane: true)
case "kokoro": engine = KokoroEngine(dir, voice)
case "chatterbox": engine = ChatterboxEngine()
case "qwen": engine = QwenEngine(dir)
default: fatalError("unknown engine")
}
let t0 = now(); try await engine.load(); let loadS = now() - t0
if ProcessInfo.processInfo.environment["FETCH"] != nil { print("fetched", loadS); exit(0) }
let t1 = now(); var coldFirst = 0.0
try await engine.speak([set.warmup]) { _ in if coldFirst == 0 { coldFirst = now() - t1 } }
let gpu0 = gpuSeconds(), cpu0 = cpuSeconds()
var firsts: [Double] = [], work = 0.0, audio = 0.0, rows: [[String: Any]] = []
for r in 1...rounds {
    for item in set.scored + set.names {
        var samples: [Float] = [], first = 0.0
        let s = now()
        try await engine.speak(item.sentences) { x in if first == 0, !x.isEmpty { first = now() - s }; samples += x }
        let el = now() - s
        let rate = (engine as? SystemEngine)?.rate ?? 24_000
        let sec = Double(samples.count) / rate
        firsts.append(first); work += el; audio += sec
        rows.append(["id": item.id, "round": r, "first_ms": first * 1000, "work_s": el, "audio_s": sec])
        try writeWAV(samples, rate: rate, to: outDir.appendingPathComponent("\(item.id)-r\(r).wav"))
    }
}
let peak = footprint()
let sorted = firsts.sorted()
let result: [String: Any] = ["engine": a[1], "voice": voice, "load_s": loadS, "cold_first_ms": coldFirst * 1000,
    "first_median_ms": sorted[sorted.count / 2] * 1000, "first_worst_ms": sorted.last! * 1000,
    "speed_x": audio / work, "audio_s": audio, "peak_added_mb": Double(peak.peak - min(peak.peak, base.now)) / 1e6,
    "resident_added_mb": (Double(peak.now) - Double(base.now)) / 1e6,
    "gpu_s_per_audio_s": (gpuSeconds() - gpu0) / audio, "cpu_s_per_audio_s": (cpuSeconds() - cpu0) / audio,
    "neural_peak_mb": neuralPeak(), "loadavg": { var l = [0.0, 0, 0]; getloadavg(&l, 3); return l[0] }(), "qwen_rolls": (engine as? QwenEngine)?.rolls ?? 0, "rows": rows]
try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: outDir.appendingPathComponent("result.json"))
for (k, v) in result.sorted(by: { $0.key < $1.key }) where k != "rows" { print(k, v) }
exit(0)
