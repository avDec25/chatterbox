import Darwin
import Foundation

struct ProcessIdentity: Codable, Hashable {
    let pid: Int32
    let seconds: UInt64
    let microseconds: UInt64

    var key: String { "\(pid)-\(seconds)-\(microseconds)" }
}

struct LocalProcess {
    let identity: ProcessIdentity
    let parent: Int32
    let terminal: UInt32
    let uid: uid_t
    let isZombie: Bool

    init?(_ pid: Int32) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        identity = ProcessIdentity(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        parent = Int32(info.pbi_ppid)
        terminal = info.e_tdev
        uid = info.pbi_uid
        isZombie = info.pbi_status == 5 // SZOMB
    }

    var executable: String? {
        var bytes = [CChar](repeating: 0, count: 4096)
        let capacity = UInt32(bytes.count)
        guard proc_pidpath(identity.pid, &bytes, capacity) > 0 else { return nil }
        return String(cString: bytes)
    }

    var hasTerminal: Bool { terminal != UInt32.max && terminal != 0 }

    var workingDirectory: String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(identity.pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            guard let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
    }

    var terminalPath: String? {
        guard hasTerminal,
              let devices = try? FileManager.default.contentsOfDirectory(atPath: "/dev") else { return nil }
        for device in devices where device.hasPrefix("tty") {
            let path = "/dev/" + device
            if controlsTerminal(at: path) { return path }
        }
        return nil
    }

    func controlsTerminal(at path: String) -> Bool {
        guard hasTerminal else { return false }
        var attributes = stat()
        return lstat(path, &attributes) == 0 && UInt32(bitPattern: attributes.st_rdev) == terminal
    }

    var provider: Provider? {
        guard let executable else { return nil }
        let name = URL(fileURLWithPath: executable).lastPathComponent
        if name == "claude" || executable.contains("/claude/versions/") {
            return .claude
        }
        if name == "codex" { return .codex }
        return nil
    }

    // Read only routing fields from the OS process record and discard the buffer.
    var launch: LaunchContext? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, identity.pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 4_194_304 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0, count < size else { return nil }
        var offset = 4
        func next() -> ArraySlice<UInt8> {
            let start = offset
            while offset < size, bytes[offset] != 0 { offset += 1 }
            let result = bytes[start..<offset]
            if offset < size { offset += 1 }
            return result
        }
        _ = next()
        while offset < size, bytes[offset] == 0 { offset += 1 }
        let arguments = (0..<count).map { _ in String(decoding: next(), as: UTF8.self) }
        var context = LaunchContext(arguments: Array(arguments.dropFirst()))
        while offset < size, bytes[offset] != 0 {
            let entry = next()
            for key in LaunchContext.routingKeys {
                let prefix = Array((key + "=").utf8)
                if entry.starts(with: prefix) {
                    context.environment[key] = String(decoding: entry.dropFirst(prefix.count), as: UTF8.self)
                    break
                }
            }
        }
        return context
    }

    static func snapshot() -> [Int32: LocalProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var pids = [Int32](repeating: 0, count: Int(count) + 128)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.size)
        let filled = proc_listallpids(&pids, capacity)
        var processes: [Int32: LocalProcess] = [:]
        for pid in pids.prefix(max(0, Int(filled))) where pid > 0 {
            if let process = LocalProcess(pid), process.uid == getuid(), !process.isZombie {
                processes[pid] = process
            }
        }
        return processes
    }
}

struct LaunchContext {
    static let routingKeys = ["TERM_PROGRAM", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_ENTRYPOINT", "CODEX_HOME", "CODEX_SQLITE_HOME"]
    var arguments: [String]
    var environment: [String: String] = [:]

    func isInteractive(_ provider: Provider) -> Bool {
        let flags = Set(arguments.prefix { $0 != "--" })
        if !flags.isDisjoint(with: ["--help", "-h", "--version", "-V"]) { return false }
        if provider == .claude {
            if !flags.isDisjoint(with: ["--print", "-p", "--background", "--bg"]) { return false }
            return !["config", "doctor", "install", "update", "mcp", "auth", "plugin", "agents", "logs"]
                .contains(arguments.first ?? "")
        }
        let optionsWithValues: Set<String> = ["-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
                                             "--env", "-i", "--image", "-m", "--model", "--local-provider", "-p",
                                             "--profile", "-s", "--sandbox", "-C", "--cd", "-a", "--ask-for-approval"]
        var skipValue = false
        for argument in arguments {
            if skipValue { skipValue = false; continue }
            if argument == "--" { break }
            if argument.hasPrefix("-") { skipValue = optionsWithValues.contains(argument); continue }
            return !["agents", "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server",
                     "remote-control", "app", "completion", "update", "doctor", "sandbox", "debug", "queue",
                     "archive", "delete", "migrate-rollouts", "migrate-nfs-db", "unarchive", "exec-server",
                     "features", "help"].contains(argument)
        }
        return true
    }

    func explicitID(_ provider: Provider) -> String? {
        let options = provider == .claude ? ["--session-id", "--resume", "-r"] : ["resume"]
        for (arg, next) in zip(arguments, arguments.dropFirst()) where options.contains(arg) {
            if UUID(uuidString: next) != nil, !arguments.contains("--fork-session") { return next.lowercased() }
        }
        return nil
    }
}

enum Host: String {
    case terminal = "Terminal"
    case iterm = "iTerm2"
    case ghostty = "Ghostty"
    case code = "VS Code"
    case unknown = "Terminal host"

    var bundleID: String? {
        switch self {
        case .terminal: return "com.apple.Terminal"
        case .iterm: return "com.googlecode.iterm2"
        case .ghostty: return "com.mitchellh.ghostty"
        case .code: return "com.microsoft.VSCode"
        case .unknown: return nil
        }
    }

    static func ghosttySupportsTTY(at bundle: Bundle) -> Bool {
        guard let dictionary = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let file = bundle.url(forResource: dictionary, withExtension: nil),
              let definition = try? String(contentsOf: file, encoding: .utf8) else { return false }
        return definition.contains("name=\"tty\"") && definition.contains("name=\"focus\"")
    }

    static func find(ancestors: [LocalProcess], environment: [String: String]) -> Host {
        for ancestor in ancestors {
            if let path = ancestor.executable {
                if path.contains("/Ghostty.app/") { return .ghostty }
                if path.contains("/iTerm.app/") || path.contains("/iTerm2.app/") { return .iterm }
                if path.contains("/Terminal.app/") { return .terminal }
                if path.contains("/Visual Studio Code.app/") || path.contains("/Visual Studio Code - Insiders.app/") {
                    return .code
                }
            }
        }
        switch environment["TERM_PROGRAM"]?.lowercased() {
        case "apple_terminal": return .terminal
        case "iterm.app": return .iterm
        case "ghostty": return .ghostty
        case "vscode": return .code
        default: return .unknown
        }
    }
}

func ancestors(of process: LocalProcess, in processes: [Int32: LocalProcess]) -> [LocalProcess] {
    var chain = [process]
    var seen = Set([process.identity.pid])
    while let current = chain.last, let parent = processes[current.parent],
          parent.identity.seconds <= current.identity.seconds, seen.insert(parent.identity.pid).inserted {
        chain.append(parent)
    }
    return chain
}
