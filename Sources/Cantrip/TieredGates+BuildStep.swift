import Foundation

/// The compile step of a gate that runs `swift test`, run before it with a limit of its own.
///
/// `swift test` compiles and then tests under one clock, and only the compile depends on how much
/// changed and what else this Mac is building: host-swift-ship's tests take under a minute, its
/// compile took from none to more than its whole 240 s limit, so a merge was refused before a single
/// test had run. Compiled first, the gate's own limit judges its tests alone, unchanged.
///
/// It never decides pass or fail: when it fails, the gate's own command runs and reports why. Only
/// reaching its own limit ends the gate, as timed out.
enum GateBuildStep {
    /// The compile may take this many times the gate's limit (600 s at most, like every gate).
    static let limitFactor = 4.0

    /// `swift build` takes these too, and they change what is built: they are passed on.
    private static let buildOptions: Set<String> = [
        "-c", "--configuration", "--package-path", "--scratch-path", "--build-path", "--cache-path", "--config-path",
        "--security-path", "--triple", "--sdk", "--toolchain", "--swift-sdk", "--build-system", "-j", "--jobs",
        "-Xswiftc", "-Xcc", "-Xcxx", "-Xlinker", "--sanitize", "--traits",
    ]
    private static let buildFlags: Set<String> = ["--disable-sandbox", "-v", "--verbose", "-q", "--quiet"]
    /// These only choose and report tests.
    private static let testOptions: Set<String> = ["--filter", "--skip", "--num-workers", "--xunit-output"]
    private static let testFlags: Set<String> = ["--parallel", "--no-parallel"]

    /// The step for `gate`; nil when it isn't `swift test`, or has an option this doesn't know (its
    /// build might then be another one than the tests need, and they would compile again).
    static func step(for gate: TieredCommandGate) -> TieredCommandGate? {
        guard (gate.script ?? "").isEmpty, let executable = gate.executable,
              URL(fileURLWithPath: executable).lastPathComponent == "swift",
              let arguments = gate.arguments, arguments.first == "test" else { return nil }
        var build = ["build", "--build-tests"]
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            let name = argument.hasPrefix("--") ? String(argument.prefix { $0 != "=" }) : argument
            let isBuild = buildOptions.contains(name)
            if isBuild || testOptions.contains(name) {
                var words = [argument]
                if name == argument {
                    guard let value = rest.popFirst() else { return nil }
                    words.append(value)
                }
                if isBuild { build += words }
            } else if buildFlags.contains(argument) {
                build.append(argument)
            } else if !testFlags.contains(argument) {
                return nil
            }
        }
        var step = gate
        step.arguments = build
        step.timeoutSeconds = Int((gate.effectiveTimeout * limitFactor).rounded())
        return step
    }
}
