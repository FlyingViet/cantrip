import Darwin
import Foundation

enum FleetRouteCLI {
    struct Diagnostic: Encodable {
        let route: FleetSSHRoute.Kind
        let address: String
        let interface: String
        let ssh: [String]
    }

    static func invocation(_ tool: String, operands: [String], route: FleetSSHRoute) throws -> [String] {
        if tool == "ssh" {
            guard !operands.isEmpty else { throw CantripCLI.Failure(message: "Expected a remote command.", code: 64) }
            let command = operands.count == 1 ? operands[0] : operands.map(FleetRunEngine.posixSingleQuote).joined(separator: " ")
            return route.ssh + [command]
        }
        guard ["scp", "rsync"].contains(tool), operands.count == 2,
              operands.filter({ $0.hasPrefix(":") }).count == 1,
              operands.allSatisfy({ !$0.isEmpty && $0 != ":" && !$0.hasPrefix("::")
                  && ($0.hasPrefix(":") || !$0.contains(":")) }) else {
            throw CantripCLI.Failure(message: "Use one local path and one remote :path.", code: 64)
        }
        let paths = operands.map { $0.hasPrefix(":") ? route.target + $0 : $0 }
        if tool == "scp" {
            return ["/usr/bin/scp"] + route.options + ["--"] + paths
        }
        // The selector only generates whitespace-free, validated option tokens. Never
        // put file names or a caller-provided shell expression in rsync's -e argument.
        let shell = (["/usr/bin/ssh"] + route.options).joined(separator: " ")
        return ["/usr/bin/rsync", "-a", "-e", shell, "--"] + paths
    }

    static func run(_ tool: String, _ arguments: [String], coordinator: FleetCoordinator) throws -> Int32 {
        var args = arguments[...]
        guard let id = args.popFirst(), let worker = coordinator.loadConfig().workers.first(where: { $0.id == id }),
              worker.isEnabled, worker.hasSafeSSHTarget, let profile = worker.activeRoutes else {
            throw CantripCLI.Failure(message: "Expected an enabled SSH worker with matching sshRoutes.", code: 64)
        }
        var via: FleetSSHRoute.Kind?
        var json = false
        var refresh = false
        while let option = args.popFirst() {
            if option == "--", tool != "route" { break }
            switch option {
            case "--via":
                guard let name = args.popFirst(), let link = FleetSSHRoute.Kind(rawValue: name), via == nil else {
                    throw CantripCLI.Failure(message: "Expected one of thunderbolt, ethernet, tailscale.", code: 64)
                }
                via = link
            case "--json" where tool == "route": json = true
            case "--refresh": refresh = true
            default: throw CantripCLI.Failure(message: FleetCLI.usage, code: 64)
            }
        }
        let route: FleetSSHRoute
        do { route = try FleetSSHRouter().select(profile, via: via, refresh: refresh) }
        catch { throw CantripCLI.Failure(message: error.localizedDescription, code: 69) }
        if tool == "route" {
            if json {
                let report = Diagnostic(route: route.route, address: route.address, interface: route.interface, ssh: route.ssh)
                print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            } else {
                print("\(id): \(route.route.rawValue) via \(route.interface) (\(route.address))")
            }
            return 0
        }
        // Preserve binary stdin/stdout, caller timeouts, signals and the exact exit status.
        // There is no reconnect loop once any part of the caller's command could have run.
        let argv = try invocation(tool, operands: Array(args), route: route)
        var pointers = argv.map { strdup($0) } + [nil]
        defer { for pointer in pointers { free(pointer) } }
        guard !pointers.dropLast().contains(where: { $0 == nil }) else {
            throw CantripCLI.Failure(message: "Cannot allocate transfer arguments.")
        }
        execv(argv[0], &pointers)
        throw CantripCLI.Failure(message: "Cannot start \(tool): \(String(cString: strerror(errno)))")
    }
}
