import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// What this Mac can do (design section 10.3): read, never changed. Runs only in a cluster.
struct ClusterProbe {
    var capabilities: [String]
    var signins: [String: SigninState]
    var details: [String: Any]

    var json: [String: Any] {
        ["protocol": ClusterProtocol.version, "capabilities": capabilities, "signins": signins.mapValues(\.rawValue), "details": details]
    }

    static func signins(_ statuses: [BackendStatus]) -> [String: SigninState] {
        Dictionary(uniqueKeysWithValues: statuses.map { s in
            let state: SigninState
            switch s.signedIn {
            case true?: state = .verified
            case false?: state = s.lastAuthError != nil && s.state == .signedOut && s.lastSuccessAt != nil ? .expired : .signedOut
            case nil: state = s.state == .notInstalled ? .signedOut : .unknown
            }
            return (s.id, state)
        })
    }

    private static func output(_ path: String, _ arguments: [String], timeout: TimeInterval = 20) -> String? {
        ProcessRunner.output(path, arguments, timeout: timeout)
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        return sysctlbyname(name, &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : ""
    }

    /// Free, inactive and purgeable pages: what a new job could use.
    private static func freeMemoryBytes() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return 0 }
        return Double(UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)) * Double(getpagesize())
    }

    static func xcodeVersions(applications: URL = URL(fileURLWithPath: "/Applications")) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: applications.path)) ?? []
        return names.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.compactMap { name in
            NSDictionary(contentsOf: applications.appendingPathComponent("\(name)/Contents/version.plist"))?["CFBundleShortVersionString"] as? String
        }.sorted()
    }

    static func simulatorRuntimes(_ json: String) -> [String] {
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        return ((object?["runtimes"] as? [[String: Any]]) ?? []).filter { $0["isAvailable"] as? Bool != false }.compactMap { $0["name"] as? String }.sorted()
    }

    /// Slow parts (Xcode, simulators, Docker); call off the main actor.
    static func run(signins: [String: SigninState]) -> ClusterProbe {
        let gb = 1_073_741_824.0
        func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var caps = ["macos", "service-host"]
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        caps.append("arch:\(arch)")
        let xcode = xcodeVersions()
        var toolchain: [String] = []
        if let text = output("/usr/bin/xcrun", ["swift", "--version"]), let r = text.range(of: #"Swift version [0-9.]+"#, options: .regularExpression) {
            toolchain.append(text[r].replacingOccurrences(of: " version", with: ""))
            caps.append("swift-macos")
        }
        var runtimes: [String] = []
        if !xcode.isEmpty {
            caps.append("xcode")
            runtimes = simulatorRuntimes(output("/usr/bin/xcrun", ["simctl", "list", "runtimes", "-j"]) ?? "")
            if !runtimes.isEmpty { caps.append("simulator") }
        }
        // Counts identities only; no key is read.
        if let ids = output("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]), !ids.contains("     0 valid identities found") {
            caps.append("signing")
        }
        var docker: [String: Any] = ["engine": NSNull(), "socket": false, "note": "Docker not installed"]
        if let path = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker"].first(where: FileManager.default.isExecutableFile(atPath:)),
           let engine = output(path, ["version", "--format", "{{.Server.Version}}"], timeout: 5)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if !engine.isEmpty, engine.range(of: "^[0-9]", options: .regularExpression) != nil {
                docker = ["engine": engine, "socket": false, "note": "docker CLI"]
                caps.append("docker")
            } else {
                docker["note"] = "docker CLI without engine"
            }
        }
        let gpu = sysctl("machdep.cpu.brand_string")
        if arch == "arm64" { caps.append("gpu-metal") }
        let home = NSHomeDirectory()
        if access("\(home)/Library/Messages/chat.db", R_OK) == 0 { caps += ["private:messages", "private:mail"] }
        if output("/usr/bin/pmset", ["-g", "batt"], timeout: 5)?.contains("InternalBattery") == true { caps.append("battery") }
        for (id, state) in signins where state == .verified { caps.append("backend:\(id)") }
        let disk = try? FileManager.default.attributesOfFileSystem(forPath: home)
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        let cores = ProcessInfo.processInfo.processorCount
        let slots = max(1, cores / 4)
        var details: [String: Any] = [
            "os": "macOS", "osVersion": "\(version.majorVersion).\(version.minorVersion)", "arch": arch, "cores": cores,
            "totalRamGB": round1(total / gb), "freeRamGB": round1(min(freeMemoryBytes(), total) / gb), "container": false, "docker": docker,
            "slotsTotal": slots, "slotsFree": slots, "gpu": gpu, "xcode": xcode, "simulatorRuntimes": runtimes, "toolchain": toolchain, "pendingManualSteps": [String](),
        ]
        if let build = PendingUpdate.buildIdentity(of: Bundle.main.bundleURL) {
            details["build"] = build
            details["buildDate"] = PendingUpdate.buildDate(of: Bundle.main.bundleURL)
        }
        if let disk, let size = disk[.systemSize] as? NSNumber, let free = disk[.systemFreeSize] as? NSNumber {
            details["disk"] = ["path": home, "totalGB": round1(size.doubleValue / gb), "freeGB": round1(free.doubleValue / gb)]
        }
        return ClusterProbe(capabilities: ClusterCapabilities.sanitize(caps, tier: .member), signins: signins, details: details)
    }
}
#endif
