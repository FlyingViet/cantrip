#if DEBUG
import CryptoKit
import Foundation

/// Simulator QA without an iPhone: launch with `CANTRIP_WATCH_QA` set to base64 JSON
/// `{"deviceID", "tailnet", "privateKeyRaw" (base64 32-byte P-256 key), "audioFile" (optional)}`.
/// With `audioFile`, that clip is sent instead of a recording; `"autoStart": true` starts a turn at launch;
/// `"talkIntent": true` runs Talk to Cantrip's `perform()` at launch, as the system does for the intent
/// (`"talkIntentAfter": seconds` runs it later, with the app already open).
/// Optional `"surfaces"` (array of `WatchSurface`), `"phase"`, `"transcript"`, `"reply"`, `"duplexLive"`,
/// `"luminanceReduced"`, `"workingTabCount"`, `"totalTabCount"`, `"duplexReady"`, `"fallbackReason"`,
/// `"faceMode"`, and `"fixedEpoch"` render deterministic visual states in the Watch simulator for
/// HIG & layout verification.
struct WatchQA {
    let configuration: CantripWatchConfiguration
    let signer: CantripDeviceSigner
    let audioFile: URL?
    let autoStart: Bool
    let talkIntent: Bool
    let talkIntentAfter: Double
    let surfaces: [WatchSurface]
    let phase: String?
    let transcript: String?
    let reply: String?
    let duplexLive: Bool
    let luminanceReduced: Bool
    let workingTabCount: Int?
    let totalTabCount: Int?
    let duplexReady: Bool?
    let fallbackReason: String?
    let faceMode: Bool?
    let pendantAlwaysOn: Bool?
    let fixedDate: Date?
    let dockHint: String?
    let mascotName: String?
    let activeMascotID: String?
    let mascotPack: CantripHostMascotSummary?
    let duplexMuted: Bool

    static let current: WatchQA? = parse(ProcessInfo.processInfo.environment["CANTRIP_WATCH_QA"])

    static func parse(_ raw: String?) -> WatchQA? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let data = Data(base64Encoded: padded(raw)),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let deviceID = json["deviceID"] as? String, !deviceID.isEmpty,
              let tailnet = CantripWatchURL.origin(json["tailnet"] as? String),
              let keyText = json["privateKeyRaw"] as? String,
              let keyData = Data(base64Encoded: padded(keyText)),
              let key = try? P256.Signing.PrivateKey(rawRepresentation: keyData)
        else { return nil }
        let audioPath = (json["audioFile"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var decodedSurfaces: [WatchSurface] = []
        if let rawSurfaces = json["surfaces"],
           JSONSerialization.isValidJSONObject(rawSurfaces),
           let sData = try? JSONSerialization.data(withJSONObject: rawSurfaces),
           let parsed = try? JSONDecoder().decode([WatchSurface].self, from: sData) {
            decodedSurfaces = parsed
        }
        var decodedPack: CantripHostMascotSummary?
        if let rawPack = json["mascotPack"],
           JSONSerialization.isValidJSONObject(rawPack),
           let pData = try? JSONSerialization.data(withJSONObject: rawPack) {
            decodedPack = try? JSONDecoder().decode(CantripHostMascotSummary.self, from: pData)
        }
        let fixedEpoch = json["fixedEpoch"] as? Double
        return WatchQA(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID, tailnet: tailnet,
                internet: CantripWatchURL.origin(json["internet"] as? String),
                serverName: "QA Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            audioFile: audioPath.map { URL(fileURLWithPath: $0) },
            autoStart: json["autoStart"] as? Bool ?? false,
            talkIntent: json["talkIntent"] as? Bool ?? false,
            talkIntentAfter: json["talkIntentAfter"] as? Double ?? 0,
            surfaces: decodedSurfaces,
            phase: json["phase"] as? String,
            transcript: json["transcript"] as? String,
            reply: json["reply"] as? String,
            duplexLive: json["duplexLive"] as? Bool ?? false,
            luminanceReduced: json["luminanceReduced"] as? Bool ?? false,
            workingTabCount: json["workingTabCount"] as? Int,
            totalTabCount: json["totalTabCount"] as? Int,
            duplexReady: json["duplexReady"] as? Bool,
            fallbackReason: json["fallbackReason"] as? String,
            faceMode: json["faceMode"] as? Bool,
            pendantAlwaysOn: json["pendantAlwaysOn"] as? Bool,
            fixedDate: fixedEpoch.map { Date(timeIntervalSince1970: $0) },
            dockHint: json["dockHint"] as? String,
            mascotName: json["mascotName"] as? String,
            activeMascotID: json["activeMascotID"] as? String,
            mascotPack: decodedPack,
            duplexMuted: json["duplexMuted"] as? Bool ?? false
        )
    }

    private static func padded(_ base64: String) -> String {
        let standard = base64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)
    }
}
#endif
