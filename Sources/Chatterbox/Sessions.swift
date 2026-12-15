import AppKit
import Foundation

enum Provider: String, Codable, CaseIterable {
    case claude, codex
    var title: String { self == .claude ? "Claude" : "Codex" }
}

enum Activity: String, Codable, CaseIterable {
    case working = "Working"
    case tool = "Using a tool"
    case waiting = "Waiting for input"
    case approval = "Waiting for approval"
    case ready = "Ready"
    case error = "Error"
    case unknown = "Activity unknown"

    static func hook(_ event: String, notification: String?, toolName: String? = nil) -> Activity? {
        switch event {
        case "SessionStart", "Stop", "Interrupt": return .ready
        case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure": return .working
        case "PreToolUse":
            return ["askuserquestion", "request_user_input"].contains(toolName?.lowercased() ?? "") ? .waiting : .tool
        case "PermissionRequest": return .approval
        case "StopFailure": return .error
        case "Notification":
            switch notification {
            case "permission_prompt": return .approval
            case "elicitation_dialog": return .waiting
            default: return nil
            }
        default: return nil
        }
    }

    var showsTool: Bool { self == .tool || self == .approval || self == .waiting }
}

struct ToolActivity: Codable, Equatable {
    let name: String
    let file: String?

    init?(name: String?, path: String?) {
        guard let name, !name.isEmpty, name.utf8.count <= 160,
              name.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                      || [45, 46, 58, 95].contains(byte)
              }) else { return nil }
        self.name = name
        file = path.flatMap { $0.isEmpty ? nil : projectName($0) }.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
    }

    var action: String {
        switch name.lowercased() {
        case "bash", "exec_command", "shell", "shell_command", "terminal": return "Running a shell command"
        case "read", "read_file": return file.map { "Reading \($0)" } ?? "Reading a file"
        case "edit", "multiedit", "apply_patch": return file.map { "Editing \($0)" } ?? "Editing files"
        case "write", "write_file": return file.map { "Writing \($0)" } ?? "Writing a file"
        case "grep", "glob", "search", "rg": return "Searching files"
        case "websearch", "web_search": return "Searching the web"
        case "agent", "task", "spawn_agent": return "Running a subagent"
        default: return "Using \(name)"
        }
    }

    var subject: String {
        switch name.lowercased() {
        case "bash", "exec_command", "shell", "shell_command", "terminal": return "Shell command"
        default: return [name, file].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

enum LocalData {
    static var directory: URL {
        if let override = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Chatterbox", isDirectory: true)
    }

    static func folder(_ name: String) -> URL { directory.appendingPathComponent(name, isDirectory: true) }

    static func files(_ name: String) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder(name),
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])) ?? []
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size <= 1_048_576, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

struct HookInput: Decodable {
    let session_id: String
    let hook_event_name: String
    let cwd: String?
    let notification_type: String?
    let transcript_path: String?
    let tool_name: String?
    private let tool_input: FileInput?

    private struct FileInput: Decodable {
        let file_path: String?
        let path: String?

        init(from decoder: Decoder) {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            file_path = try? fields?.decode(String.self, forKey: .file_path)
            path = try? fields?.decode(String.self, forKey: .path)
        }

        private enum CodingKeys: String, CodingKey { case file_path, path }
    }

    var tool: ToolActivity? { ToolActivity(name: tool_name, path: tool_input?.file_path ?? tool_input?.path) }
}

struct HookRecord: Codable {
    let process: ProcessIdentity
    let provider: Provider
    let session: String
    let project: String?
    let activity: Activity?
    let timestamp: TimeInterval
    let ended: Bool
    let editor: UUID?
    let workspace: String?
    let transcript: String?
    let tool: ToolActivity?

    static func receive(_ provider: Provider) throws {
        let timestamp = Date().timeIntervalSince1970
        let maximum = 2 * 1024 * 1024
        var bytes = Data()
        var tooLarge = false
        while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
            if !tooLarge && bytes.count + chunk.count <= maximum { bytes.append(chunk) }
            else { tooLarge = true }
        }
        guard !tooLarge,
              let input = try? JSONDecoder().decode(HookInput.self, from: bytes),
              let session = UUID(uuidString: input.session_id)?.uuidString.lowercased(),
              let selfProcess = LocalProcess(getpid()) else { return }
        let activity = Activity.hook(input.hook_event_name, notification: input.notification_type, toolName: input.tool_name)
        let ended = input.hook_event_name == "SessionEnd"
        guard activity != nil || ended else { return }
        let processes = LocalProcess.snapshot()
        let chain = ancestors(of: selfProcess, in: processes).dropFirst()
        guard let process = chain.first(where: { $0.provider == provider }) else { return }
        let launch = process.launch
        var editor: UUID?
        if process.hasTerminal {
            guard launch?.isInteractive(provider) ?? true else { return }
        } else {
            let officialFolder = provider == .claude ? "/anthropic.claude-code-" : "/openai.chatgpt-"
            let fromExtension = process.executable?.contains(officialFolder) == true
                || (provider == .claude && launch?.environment["CLAUDE_CODE_ENTRYPOINT"] == "claude-vscode")
            guard fromExtension else { return }
            let ancestorIDs = Set(chain.map(\.identity.pid))
            let owners = EditorWindow.active(in: processes, now: timestamp).filter {
                $0.supports(provider) && ancestorIDs.contains($0.pid)
            }
            guard owners.count == 1 else { return }
            editor = owners.first?.id
        }
        let key = editor == nil ? process.identity.key : process.identity.key + "-" + session
        let url = LocalData.folder("hooks").appendingPathComponent(key + ".json")
        let previous = LocalData.read(Self.self, at: url)
        if let previous, previous.timestamp > timestamp { return }
        let inheritedTool = activity == .approval && previous?.session == session && previous?.activity?.showsTool == true
            ? previous?.tool : nil
        try LocalData.write(Self(process: process.identity, provider: provider, session: session,
                                 project: input.cwd.map(projectName), activity: activity, timestamp: timestamp,
                                 ended: ended, editor: editor, workspace: editor == nil ? nil : input.cwd,
                                 transcript: provider == .claude
                                     ? input.transcript_path ?? (previous?.session == session ? previous?.transcript : nil) : nil,
                                 tool: activity?.showsTool == true ? input.tool ?? inheritedTool : nil), to: url)
    }

    static func configuration(_ provider: Provider) throws -> Data {
        let path = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var names = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd"]
        if provider == .claude { names += ["PostToolUseFailure", "Notification", "StopFailure"] }
        let command = ["type": "command", "command": "\(quoted) hook \(provider.rawValue)"]
        let hooks = Dictionary(uniqueKeysWithValues: names.map { ($0, [["hooks": [command]]]) })
        return try JSONSerialization.data(withJSONObject: ["hooks": hooks], options: [.prettyPrinted, .sortedKeys])
    }
}

func projectName(_ path: String) -> String {
    let component = URL(fileURLWithPath: path).lastPathComponent
    return String(component.filter { !$0.isNewline && !$0.isASCIIControl }.prefix(80))
}

private extension Character {
    var isASCIIControl: Bool { asciiValue.map { $0 < 32 || $0 == 127 } ?? false }
}

struct ClaudePresence: Decodable {
    let pid: Int32
    let procStart: String?
    let pidDomain: String?
    let sessionId: UUID
    let kind: String?
    let entrypoint: String?
    let cwd: String?
    let status: String?
    let startedAt: Double?
    let statusUpdatedAt: Double?

    func matches(_ process: LocalProcess) -> Bool {
        guard pid == process.identity.pid, pidDomain == "darwin",
              kind == "interactive", entrypoint == "cli", let procStart else { return false }
        let start = Double(process.identity.seconds)
        if let startedAt, startedAt / 1000 < start - 1 { return false }
        return [TimeZone(secondsFromGMT: 0)!, .current].contains { zone in
            Self.startDate(procStart, in: zone).map { abs($0.timeIntervalSince1970 - start) <= 1 } ?? false
        }
    }

    static func startDate(_ date: String, in timeZone: TimeZone = .current) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter.date(from: date.split(separator: " ").joined(separator: " "))
    }

    var activity: Activity {
        switch status {
        case "busy": return .working
        case "idle", "shell": return .ready
        default: return .unknown
        }
    }
}

struct EditorWindow: Decodable {
    struct Terminal: Decodable {
        let id: UUID
        let pid: Int32
    }
    struct Thread: Decodable {
        let id: UUID
        let provider: Provider
        let conversation: UUID
        let project: String?
        let activity: Activity
        let updatedAt: TimeInterval
        let tool: ToolActivity?
    }
    let id: UUID
    let pid: Int32
    let timestamp: TimeInterval
    let terminals: [Terminal]
    let threads: [Thread]
    let claudeExtension: Bool?
    let codexExtension: Bool?
    let focused: Bool?
    let activeTerminal: UUID?
    let focusedThread: UUID?

    func supports(_ provider: Provider) -> Bool {
        provider == .claude ? claudeExtension == true : codexExtension == true
    }

    static func active(in processes: [Int32: LocalProcess], now: TimeInterval) -> [Self] {
        LocalData.files("editors").compactMap { file in
            guard let window = LocalData.read(Self.self, at: file),
                  window.id.uuidString.lowercased() + ".json" == file.lastPathComponent,
                  let process = processes[window.pid],
                  Double(process.identity.seconds) <= window.timestamp,
                  now - window.timestamp < 8, window.timestamp - now < 3 else {
                if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   now - modified.timeIntervalSince1970 > 86_400 { try? FileManager.default.removeItem(at: file) }
                return nil
            }
            return window
        }
    }
}

enum Destination: Equatable {
    case terminal(Host, String)
    case editor(UUID, UUID)
    case claudeEditor(UUID, session: UUID, workspace: String)
    case editorWindow(UUID)
    case host(Host)
    case unavailable

    var action: String {
        switch self {
        case .terminal, .editor: return "Switch to chat"
        case .claudeEditor: return "Open Claude session in VS Code"
        case .editorWindow: return "Open owning VS Code window"
        case .host(let host): return "Open \(host.rawValue)"
        case .unavailable: return "Focus unavailable"
        }
    }

    var precision: Int {
        switch self {
        case .terminal, .editor: return 2
        case .claudeEditor, .editorWindow, .host: return 1
        case .unavailable: return 0
        }
    }
}

struct ChatRoute: Equatable {
    let identity: ProcessIdentity
    let destination: Destination
    let activity: Activity
    let updatedAt: TimeInterval
    let project: String?
    let host: Host
    var tool: ToolActivity? = nil
    var lastWork: LastWork? = nil
}

struct Chat: Identifiable, Equatable {
    let id: String
    let provider: Provider
    let routes: [ChatRoute]

    var primary: ChatRoute { routes[0] }
    var lastWork: LastWork? { routes.compactMap(\.lastWork).max { $0.completedAt < $1.completedAt } }

    static func focusedID(at destination: Destination, in chats: [Chat]) -> String? {
        switch destination {
        case .terminal, .editor: break
        default: return nil
        }
        let matching = chats.filter { $0.routes.contains { $0.destination == destination } }
        return matching.count == 1 ? matching[0].id : nil
    }
    private var activityRoute: ChatRoute? { routes.filter { $0.activity != .unknown }.max { $0.updatedAt < $1.updatedAt } }
    var activity: Activity { activityRoute?.activity ?? .unknown }
    var statusLine: String {
        switch activity {
        case .tool: return activityRoute?.tool?.action ?? activity.rawValue
        case .ready: return "Ready for a prompt"
        case .unknown: return provider == .codex ? "Codex activity unavailable" : "Claude activity unavailable"
        default: return activity.rawValue
        }
    }
    var activityDetail: String? { activity == .approval ? activityRoute?.tool?.subject : nil }
    var folderLabel: String { primary.project ?? "Session \(shortID)" }
    var contextLine: String {
        [activityDetail, folderLabel].compactMap { $0 }.joined(separator: " · ")
    }

    private var shortID: String {
        let parts = id.split(separator: ":")
        return String((parts.last ?? "").prefix(8))
    }
    var title: String {
        [provider.title, primary.project, primary.host.rawValue].compactMap { $0 }.joined(separator: " · ")
    }

    static func assemble(_ entries: [(String, Provider, ChatRoute)]) -> [Chat] {
        Dictionary(grouping: entries, by: { $0.0 }).compactMap { id, entries in
            guard let provider = entries.first?.1 else { return nil }
            let routes = entries.map(\.2).sorted {
                if $0.destination.precision != $1.destination.precision {
                    return $0.destination.precision > $1.destination.precision
                }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.identity.key < $1.identity.key
            }
            return Chat(id: id, provider: provider, routes: routes)
        }
    }
}

actor Discovery {
    private var codexActivity = CodexActivity()

    private struct TerminalChat {
        let process: LocalProcess
        let provider: Provider
        let launch: LaunchContext?
        let parents: [LocalProcess]
        let hook: HookRecord?
    }

    private struct Telemetry {
        let id: String?
        let activity: Activity
        let updatedAt: TimeInterval
        let project: String?
        let tool: ToolActivity?
    }

    static func scanOnce() -> [Chat] {
        var codexActivity = CodexActivity()
        return scan(codexActivity: &codexActivity)
    }

    func scan() -> [Chat] { Self.scan(codexActivity: &codexActivity) }

    private static func scan(codexActivity: inout CodexActivity) -> [Chat] {
        let now = Date().timeIntervalSince1970
        let processes = LocalProcess.snapshot()
        let editors = EditorWindow.active(in: processes, now: now)
        var seenHooks: Set<String> = []
        var entries: [(String, Provider, ChatRoute)] = []
        let terminals: [TerminalChat] = processes.values.compactMap { process in
            guard process.hasTerminal, let provider = process.provider else { return nil }
            let context = process.launch
            guard context?.isInteractive(provider) ?? true else { return nil }
            let parents = ancestors(of: process, in: processes)
            // A JS launcher and its native child can share a terminal. Track the outer provider only.
            guard !parents.dropFirst().contains(where: { $0.terminal == process.terminal && $0.provider == provider }) else {
                return nil
            }
            let filename = process.identity.key + ".json"
            let hook = LocalData.read(HookRecord.self, at: LocalData.folder("hooks").appendingPathComponent(filename))
                .flatMap { $0.process == process.identity && $0.provider == provider ? $0 : nil }
            if hook != nil { seenHooks.insert(filename) }
            if hook?.ended == true { return nil }
            return TerminalChat(process: process, provider: provider, launch: context, parents: parents, hook: hook)
        }
        let codex = codexActivity.scan(terminals.filter { $0.provider == .codex }.map {
            CodexTerminal(process: $0.process, launch: $0.launch, hookSession: $0.hook?.session)
        })
        for terminal in terminals {
            let process = terminal.process
            let provider = terminal.provider
            let telemetry: Telemetry
            switch provider {
            case .claude: telemetry = claudeTelemetry(terminal, now: now)
            case .codex: telemetry = codexTelemetry(terminal, observed: codex[process.identity], now: now)
            }
            let host = Host.find(ancestors: Array(terminal.parents.dropFirst()), environment: terminal.launch?.environment ?? [:])
            let target = destination(for: process, chain: terminal.parents, host: host, editors: editors)
            let id = telemetry.id ?? terminal.launch?.explicitID(provider) ?? "pid:" + process.identity.key
            let workspace = process.workingDirectory
            let lastWork = provider == .claude
                ? ClaudeLastWork.read(session: id, home: ClaudeLastWork.home(terminal.launch?.environment ?? [:]),
                                      workspace: workspace, transcript: terminal.hook?.transcript)
                : codex[process.identity]?.lastWork
            let route = ChatRoute(identity: process.identity, destination: target,
                                  activity: telemetry.activity, updatedAt: telemetry.updatedAt,
                                  project: telemetry.project ?? workspace.map(projectName),
                                  host: host, tool: telemetry.tool, lastWork: lastWork)
            entries.append((provider.rawValue + ":" + id, provider, route))
        }
        for editor in editors {
            guard let process = processes[editor.pid] else { continue }
            let environment = process.launch?.environment ?? [:]
            for thread in editor.threads {
                let session = thread.conversation.uuidString.lowercased()
                let route = ChatRoute(identity: process.identity, destination: .editor(editor.id, thread.id),
                                      activity: thread.activity, updatedAt: thread.updatedAt,
                                      project: thread.project, host: .code, tool: thread.tool,
                                      lastWork: lastWork(in: thread.provider, session: session, environment: environment))
                entries.append((thread.provider.rawValue + ":" + session, thread.provider, route))
            }
        }
        for file in LocalData.files("hooks") where !seenHooks.contains(file.lastPathComponent) {
            guard let record = LocalData.read(HookRecord.self, at: file) else { continue }
            guard let owner = processes[record.process.pid], owner.identity == record.process else {
                if now - record.timestamp <= 60 { continue }
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard !record.ended,
                  let editor = editors.first(where: { $0.id == record.editor && $0.supports(record.provider) }),
                  ancestors(of: owner, in: processes).contains(where: { $0.identity.pid == editor.pid }) else { continue }
            var target = Destination.editorWindow(editor.id)
            if record.provider == .claude, let id = UUID(uuidString: record.session), let workspace = record.workspace,
               let transcript = record.transcript, FileManager.default.fileExists(atPath: transcript) {
                target = .claudeEditor(editor.id, session: id, workspace: workspace)
            }
            let route = ChatRoute(identity: record.process, destination: target, activity: record.activity ?? .unknown,
                                  updatedAt: record.timestamp, project: record.project, host: .code, tool: record.tool,
                                  lastWork: lastWork(in: record.provider, session: record.session,
                                                     environment: owner.launch?.environment ?? [:],
                                                     workspace: record.workspace, transcript: record.transcript))
            entries.append((record.provider.rawValue + ":" + record.session, record.provider, route))
        }
        return Chat.assemble(entries)
    }

    private static func lastWork(in provider: Provider, session: String, environment: [String: String],
                                 workspace: String? = nil, transcript: String? = nil) -> LastWork? {
        switch provider {
        case .claude:
            return ClaudeLastWork.read(session: session, home: ClaudeLastWork.home(environment),
                                      workspace: workspace, transcript: transcript)
        case .codex:
            return CodexActivity.lastWork(for: session, environment: environment)
        }
    }

    private static func claudeTelemetry(_ terminal: TerminalChat, now: TimeInterval) -> Telemetry {
        let presence = claudePresence(terminal.process, environment: terminal.launch?.environment ?? [:])
        let hook = terminal.hook
        let timestamp = (presence?.statusUpdatedAt ?? 0) / 1000
        let usePresence = presence?.activity != .unknown && timestamp > (hook?.timestamp ?? 0)
            && (hook == nil || [Activity.ready, .working].contains(hook?.activity ?? .unknown))
        let id = hook?.session ?? presence?.sessionId.uuidString.lowercased()
        let project = hook?.project ?? presence?.cwd.map(projectName)
        if usePresence || hook == nil {
            let activity = presence?.activity ?? .unknown
            return Telemetry(id: id, activity: activity == .working && timestamp > 0 && now - timestamp > 1800 ? .unknown : activity,
                             updatedAt: timestamp, project: project, tool: nil)
        }
        return hookTelemetry(hook, now: now)
    }

    private static func codexTelemetry(_ terminal: TerminalChat, observed: CodexObservation?, now: TimeInterval) -> Telemetry {
        let hook = terminal.hook
        if let observed, hook == nil || (observed.activity != .unknown && observed.updatedAt > (hook?.timestamp ?? 0)) {
            return Telemetry(id: observed.sessionID, activity: observed.activity, updatedAt: observed.updatedAt,
                             project: hook?.project, tool: observed.tool)
        }
        return hookTelemetry(hook, now: now)
    }

    private static func hookTelemetry(_ hook: HookRecord?, now: TimeInterval) -> Telemetry {
        let updatedAt = hook?.timestamp ?? 0
        let activity = hook?.activity ?? .unknown
        let busy = activity == .working || activity == .tool
        let status = busy && now - updatedAt > 1800 ? .unknown : activity
        return Telemetry(id: hook?.session, activity: status, updatedAt: updatedAt, project: hook?.project,
                         tool: status.showsTool ? hook?.tool : nil)
    }

    private static func claudePresence(_ process: LocalProcess, environment: [String: String]) -> ClaudePresence? {
        let file = ClaudeLastWork.home(environment).appendingPathComponent("sessions/\(process.identity.pid).json")
        guard let presence = LocalData.read(ClaudePresence.self, at: file), presence.matches(process) else { return nil }
        return presence
    }

    private static func destination(for process: LocalProcess, chain: [LocalProcess], host: Host,
                                    editors: [EditorWindow]) -> Destination {
        // Match the closest tracked terminal shell and require an unambiguous owner.
        for ancestor in chain {
            let matches = editors.flatMap { editor in
                editor.terminals.filter { $0.pid == ancestor.identity.pid }.map { (editor.id, $0.id) }
            }
            if matches.count == 1 { return .editor(matches[0].0, matches[0].1) }
            if matches.count > 1 { break }
        }
        if [.terminal, .iterm].contains(host), let tty = process.terminalPath { return .terminal(host, tty) }
        if host == .ghostty, let bundleID = host.bundleID,
           let url = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL,
           let bundle = Bundle(url: url), Host.ghosttySupportsTTY(at: bundle), let tty = process.terminalPath {
            return .terminal(host, tty)
        }
        return host == .unknown ? .unavailable : .host(host)
    }
}
