import Foundation

// The program that runs sandbox containers. Docker covers Docker Desktop, Colima, and OrbStack;
// Apple's `container` runs each container in its own lightweight VM on Apple silicon.
enum RuntimeKind: String {
    case docker
    case apple
}

// The network a sandbox container gets: the runtime's usual one, with internet access and a route to the Mac,
// or none at all.
enum SandboxNetwork: String {
    case bridge
    case disabled = "none"
}

// What a sandbox command needs, independent of the runtime.
struct SandboxRun {
    let name: String
    let image: String
    let workspace: String                         // host folder, symbolic links resolved
    let readOnly: [(source: String, target: String)]
    let workdir: String                            // path inside the container
    let command: String
    var network: SandboxNetwork = .bridge
}

struct RuntimeFailure: Error, CustomStringConvertible {
    let description: String
}

struct ContainerRuntime {
    let kind: RuntimeKind
    let program: String
    let environment: [String: String]

    // Arguments for `run`. Both runtimes get a non-root user, a read-only system, no capabilities,
    // memory and CPU limits, and only the workspace mounted read-write.
    func runArguments(_ run: SandboxRun) throws -> [String] {
        // --mount is a comma-separated list of key=value options, so a comma or line break in a path would
        // add options. mountRejection refuses such folders earlier; this check keeps that true here too.
        for path in [run.workspace, run.workdir] + run.readOnly.flatMap({ [$0.source, $0.target] }) {
            if path.contains(",") || path.contains("\n") || path.contains("\r") {
                throw RuntimeFailure(description: "\(path) contains a comma or line break, which cannot be passed to the container runtime safely.")
            }
        }
        var arguments = ["run", "--rm", "--init", "--name", run.name, "--label", "mac-exec=1",
                         "--user", "1000:1000", "--read-only"]
        switch kind {
        case .docker:
            // The image is built on this Mac. Without --pull never, a missing image would be looked up in a
            // registry, which could hold an unrelated image with the same name.
            arguments += [
                "--pull", "never",
                "--tmpfs", "/tmp:rw,nosuid,nodev,size=512m",
                "--tmpfs", "/home/agent:rw,nosuid,nodev,size=256m,uid=1000,gid=1000",
                "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
                "--pids-limit", "256", "--memory", "2g", "--memory-swap", "2g", "--cpus", "2",
                "--network", run.network.rawValue,
            ]
        case .apple:
            guard run.network == .bridge else { throw RuntimeFailure(description: Self.appleNeedsNetwork) }
            // Apple's runtime has no no-new-privileges or process limit, and its --tmpfs takes only a
            // path, so the home folder lives under /tmp and is created before the command runs. The
            // VM around each container is the main boundary.
            arguments += [
                "--tmpfs", "/tmp",
                "--cap-drop", "ALL", "--memory", "2g", "--cpus", "2",
                "--env", "HOME=/tmp/home",
                "--env", "NPM_CONFIG_PREFIX=/tmp/home/.npm-global",
                "--env", "PATH=/tmp/home/.local/bin:/tmp/home/.npm-global/bin:/usr/local/bin:/usr/bin:/bin",
            ]
        }
        arguments += ["--mount", "type=bind,source=\(run.workspace),target=/workspace"]
        for mount in run.readOnly {
            arguments += ["--mount", "type=bind,source=\(mount.source),target=\(mount.target),readonly"]
        }
        arguments += ["--workdir", run.workdir, run.image]
        switch kind {
        case .docker:
            arguments += ["bash", "-c", run.command]
        case .apple:
            // The command is passed as an argument, never pasted into the script.
            arguments += ["bash", "-c", #"mkdir -p "$HOME" && eval "$1""#, "bash", run.command]
        }
        return arguments
    }

    func killArguments(_ name: String) -> [String] { ["kill", name] }

    // Lists the sandbox containers, running or not. Apple's container has no label filter, so it lists every
    // container with its labels and containerNames picks out the sandbox's own.
    func listArguments() -> [String] {
        switch kind {
        case .docker: return ["ps", "--all", "--filter", "label=mac-exec=1", "--format", "{{.Names}}"]
        case .apple: return ["list", "--all", "--format", "json"]
        }
    }

    // The sandbox container names in the output of listArguments, or nil when it cannot be read.
    func containerNames(inList output: String) -> [String]? {
        switch kind {
        case .docker:
            return output.split(whereSeparator: \.isNewline).map(String.init)
        case .apple:
            guard let listed = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] else { return nil }
            return listed.compactMap { container in
                guard let configuration = container["configuration"] as? [String: Any],
                      let labels = configuration["labels"] as? [String: Any],
                      labels["mac-exec"] as? String == "1" else { return nil }
                return configuration["id"] as? String
            }
        }
    }

    func removeArguments(_ names: [String]) -> [String] { ["rm", "--force"] + names }

    func imageExistsArguments(_ image: String) -> [String] {
        switch kind {
        case .docker: return ["image", "inspect", "--format", "{{.Id}}", image]
        case .apple: return ["image", "inspect", image]
        }
    }

    // Sandbox containers run with --rm, so removing MacControl only needs to delete the image.
    func removeImageArguments(_ image: String) -> [String] {
        switch kind {
        case .docker: return ["image", "rm", "--force", image]
        case .apple: return ["image", "delete", image]
        }
    }

    func buildArguments(image: String, context: String) -> [String] {
        switch kind {
        case .docker: return ["build", "--pull", "-t", image, context]
        case .apple: return ["build", "-t", image, context]
        }
    }

    // A quick call that succeeds only when the runtime is ready to start containers.
    func readyArguments() -> [String] {
        switch kind {
        case .docker: return ["info", "--format", "{{.ServerVersion}}"]
        case .apple: return ["system", "status"]
        }
    }

    // Whether the image must be checked before each run. Apple's `container run` has no option to keep it from
    // looking up a missing image in a registry, where an unrelated image could have the same name. The check is
    // best effort: another program could still delete the image between the check and the run.
    var checksImageBeforeRun: Bool { kind == .apple }

    static let appleNeedsNetwork = "Apple's container runtime cannot run a container without a network; use Docker, or remove MAC_EXEC_NETWORK."

    // Whether this runtime can run a container with the given network.
    func supports(_ network: SandboxNetwork) -> Bool { network == .bridge || kind == .docker }

    // Recognizes a run that failed because the image has not been built.
    func isMissingImage(_ result: RunResult, image: String) -> Bool {
        switch kind {
        case .docker:
            // docker run exits with 125 when it cannot start the container at all.
            return result.exitCode == 125
                && (result.stderr.contains("Unable to find image") || result.stderr.contains("No such image"))
        case .apple:
            return result.exitCode != 0 && result.stderr.lowercased().contains("not found") && result.stderr.contains(image)
        }
    }

    // The runtime named by MAC_EXEC_RUNTIME, or nil for a value that is not a known runtime, so a typo
    // is reported instead of silently using Docker.
    static func requestedKind(_ env: [String: String]) -> RuntimeKind? {
        RuntimeKind(rawValue: env["MAC_EXEC_RUNTIME"] ?? RuntimeKind.docker.rawValue)
    }

    // MCP clients such as Claude Desktop start servers with a short PATH, so look in the usual places too.
    static func find(_ env: [String: String]) -> ContainerRuntime? {
        guard let kind = requestedKind(env) else { return nil }
        let name = kind == .docker ? "docker" : "container"
        let explicit = env[kind == .docker ? "MAC_EXEC_DOCKER" : "MAC_EXEC_CONTAINER"]
        let candidates = (explicit.map { [$0] } ?? []) + (env["PATH"] ?? "").split(separator: ":").map { "\($0)/\(name)" } + (kind == .docker
            ? ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
            : ["/usr/local/bin/container"])
        guard let program = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        if explicit != nil, program != explicit { return nil }

        var environment = env
        let folder = (program as NSString).deletingLastPathComponent
        environment["PATH"] = [folder, env["PATH"] ?? "", "/usr/local/bin", "/usr/bin", "/bin"]
            .filter { !$0.isEmpty }.joined(separator: ":")
        // MacControl.app runs its own Colima profile and points the server at it, so the user's
        // Docker context is left alone.
        if kind == .docker, let host = env["MAC_EXEC_DOCKER_HOST"], !host.isEmpty { environment["DOCKER_HOST"] = host }
        return ContainerRuntime(kind: kind, program: program, environment: environment)
    }
}

// The server process that started a sandbox container. Its name is mac-exec-o<pid>.<start>-<id>, where start is
// when that process started, so a container left behind by a server that has ended can be told apart from one
// that another server, such as Codex's while Claude Code's starts, is still running.
struct ContainerOwner: Equatable {
    let pid: pid_t
    let start: Int

    // A process can always look up its own start time; 0 is only a fallback that cannot match a real start.
    static let current = ContainerOwner(pid: getpid(), start: processStart(getpid()) ?? 0)

    // When the process started, in seconds, or nil when no such process exists.
    static func processStart(_ pid: pid_t) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_proc.p_starttime.tv_sec
    }

    func containerName() -> String { "mac-exec-o\(pid).\(start)-\(UUID().uuidString.lowercased())" }

    // The owner a container name records, or nil for a name in another form. Older versions named containers
    // mac-exec-<uuid>, which never starts with o, so their containers are left alone.
    init?(containerName name: String) {
        let prefix = "mac-exec-o"
        guard name.hasPrefix(prefix), let tag = name.dropFirst(prefix.count).split(separator: "-").first else { return nil }
        let parts = tag.split(separator: ".")
        guard parts.count == 2, let pid = pid_t(parts[0]), let start = Int(parts[1]) else { return nil }
        self.init(pid: pid, start: start)
    }

    init(pid: pid_t, start: Int) {
        self.pid = pid
        self.start = start
    }

    // Containers that are no longer wanted: this server's own, since it runs one command at a time and none is
    // running when it looks, and those of servers that have ended. Names it cannot read are left alone.
    static func leftovers(_ names: [String], me: ContainerOwner, startOf: (pid_t) -> Int?) -> [String] {
        names.filter { name in
            guard let owner = ContainerOwner(containerName: name) else { return false }
            return owner == me || startOf(owner.pid) != owner.start
        }
    }
}
