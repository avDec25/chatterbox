import Foundation

enum HookInstaller {
    private enum InstallationError: LocalizedError {
        case missingScript
        case invalidSettings(URL)
        case settingsChanged(URL)

        var errorDescription: String? {
            switch self {
            case .missingScript: return "The bundled hook installer is missing."
            case .invalidSettings(let url): return "Invalid hook settings in \(url.path)."
            case .settingsChanged(let url): return "\(url.path) changed during installation. Try again."
            }
        }
    }

    static func runScript() throws -> Int32 {
        guard let script = Bundle.module.url(forResource: "install-hooks", withExtension: "sh"),
              let executable = Bundle.main.executableURL else { throw InstallationError.missingScript }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, executable.path]
        try process.run()
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : 1
    }

    static func install(_ provider: Provider) throws {
        let environment = ProcessInfo.processInfo.environment
        let override = environment[provider == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"]
        let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".\(provider.rawValue)", isDirectory: true)
        let directory = override.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? defaultDirectory
        let filename = provider == .claude ? "settings.json" : "hooks.json"
        let url = directory.appendingPathComponent(filename).resolvingSymlinksInPath()
        let original = try readSettings(at: url)
        let command = HookRecord.hookCommand(provider)
        var settings: [String: Any] = [:]
        if let original {
            guard let object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw InstallationError.invalidSettings(url)
            }
            settings = object
        }
        guard var hooks = (settings["hooks"] ?? [String: Any]()) as? [String: Any] else {
            throw InstallationError.invalidSettings(url)
        }
        var changed = false
        for event in HookRecord.hookEvents(provider) {
            guard var existing = (hooks[event] ?? [[String: Any]]()) as? [[String: Any]] else {
                throw InstallationError.invalidSettings(url)
            }
            let installed = existing.contains { group in
                // A matcher may cover only one tool. Install the catch-all in that case.
                guard group["matcher"] == nil || group["matcher"] as? String == ""
                        || group["matcher"] as? String == "*" else { return false }
                return (group["hooks"] as? [[String: Any]])?.contains { handler in
                    handler["type"] as? String == "command" && handler["command"] as? String == command
                } == true
            }
            if !installed {
                existing.append(["hooks": [["type": "command", "command": command]]])
                hooks[event] = existing
                changed = true
            }
        }
        guard changed else { return }
        settings["hooks"] = hooks
        var data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard try readSettings(at: url) == original else { throw InstallationError.settingsChanged(url) }
        try data.write(to: url, options: .atomic)
    }

    private static func readSettings(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}
