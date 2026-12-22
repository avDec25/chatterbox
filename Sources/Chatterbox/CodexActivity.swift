import Foundation
import SQLite3

struct CodexTerminal {
    let process: ProcessIdentity
    let workingDirectory: String?
    let directory: URL
    let sessionID: String?
    let canMatchLaunch: Bool
    var controlSocket: URL?
}

extension CodexTerminal {
    init(process: LocalProcess, launch: LaunchContext?, hookSession: String?) {
        directory = CodexActivity.home(launch?.environment ?? [:])
        self.process = process.identity
        workingDirectory = process.workingDirectory
        sessionID = hookSession ?? launch?.explicitID(.codex)
        let remote = launch?.arguments.contains { $0 == "--remote" || $0.hasPrefix("--remote=") } ?? false
        canMatchLaunch = launch != nil && !(launch?.arguments.contains("resume") ?? false) && !remote
        if let launch, !remote, !launch.arguments.contains("--no-daemon") {
            let home = launch.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
            controlSocket = home.appendingPathComponent("app-server-control/app-server-control.sock")
        }
    }
}

struct CodexObservation {
    let sessionID: String
    let activity: Activity
    let updatedAt: TimeInterval
    let tool: ToolActivity?
    var lastWork: LastWork?
    var liveStatus: CodexLiveStatus?

    var effectiveActivity: Activity {
        switch liveStatus {
        case .approval: return .approval
        case .input: return .waiting
        case .idle: return .ready
        case .error: return .error
        case .active: return activity == .tool ? .tool : .working
        case nil: return activity
        }
    }
}

struct CodexActivity {
    private struct Session {
        let id: String
        let directory: URL
        var observation: CodexObservation?
        var lastRead: SuspendingClock.Instant?
    }

    private var sessions: [ProcessIdentity: Session] = [:]

    static func home(_ environment: [String: String]) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        let override = environment["CODEX_SQLITE_HOME"] ?? environment["CODEX_HOME"]
        return override.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL } ?? home
    }

    // A newly created TUI thread follows its process startup. Widening this window
    // could bind a different conversation launched from the same directory.
    static func matchesLaunch(at start: UInt64, createdAt: TimeInterval) -> Bool {
        let difference = createdAt - Double(start)
        return difference >= -1 && difference <= 8
    }

    mutating func scan(_ terminals: [CodexTerminal], now: SuspendingClock.Instant = .now) -> [ProcessIdentity: CodexObservation] {
        let live = Set(terminals.map(\.process))
        sessions = sessions.filter { live.contains($0.key) }
        let groups = Dictionary(grouping: terminals) { terminal in
            if !terminal.canMatchLaunch, let session = sessions[terminal.process],
               terminal.sessionID == nil || terminal.sessionID == session.id {
                return session.directory
            }
            return terminal.directory
        }
        var observations: [ProcessIdentity: CodexObservation] = [:]
        for (root, group) in groups {
            let state = SQLiteReadOnly.newest(prefix: "state_", at: root)
            let history = SQLiteReadOnly.newest(prefix: "thread_history_", at: root)
            for terminal in group {
                let previous = sessions[terminal.process]
                let cachedID = previous.flatMap { session in
                    group.contains { $0.process != terminal.process && $0.sessionID == session.id } ? nil : session.id
                }
                guard let id = terminal.sessionID ?? cachedID ?? Self.match(terminal, among: group, in: state) else {
                    sessions[terminal.process] = nil
                    continue
                }
                var session = previous.flatMap { $0.id == id && $0.directory == root ? $0 : nil }
                    ?? Session(id: id, directory: root)
                if var observation = history.flatMap({ Self.observation(for: id, in: $0) }) {
                    if let work = session.observation?.lastWork,
                       observation.lastWork.map({ $0.completedAt < work.completedAt }) ?? true {
                        observation.lastWork = work
                    }
                    session.observation = observation
                    session.lastRead = now
                }
                sessions[terminal.process] = session
                // A sleeping Mac should not use up the grace period for a temporary read failure.
                if let observation = session.observation, let lastRead = session.lastRead,
                   lastRead.duration(to: now) < .seconds(60) {
                    observations[terminal.process] = observation
                } else {
                    // Retain the verified route and preview even if status can no longer be confirmed.
                    observations[terminal.process] = CodexObservation(sessionID: id, activity: .unknown, updatedAt: 0,
                                                                       tool: nil, lastWork: session.observation?.lastWork)
                }
            }
        }
        let sockets = Dictionary(grouping: terminals.compactMap { terminal -> (URL, String)? in
            guard let socket = terminal.controlSocket, let observation = observations[terminal.process] else { return nil }
            return (socket, observation.sessionID)
        }, by: { $0.0 })
        let statuses = sockets.mapValues { group in
            CodexLiveStatus.read(socket: group[0].0, threads: Set(group.map { $0.1 }))
        }
        for terminal in terminals {
            guard let socket = terminal.controlSocket, let id = observations[terminal.process]?.sessionID else { continue }
            observations[terminal.process]?.liveStatus = statuses[socket]?[id]
        }
        return observations
    }

    private static func match(_ terminal: CodexTerminal, among group: [CodexTerminal], in state: SQLiteReadOnly?) -> String? {
        guard terminal.canMatchLaunch, let cwd = terminal.workingDirectory,
              let start = Int64(exactly: terminal.process.seconds) else { return nil }
        // The shared app server can record the polling client's name as the
        // originator. Keep the terminal, directory, and launch-time checks.
        let rows = state?.read("""
            SELECT id, created_at_ms
            FROM threads
            WHERE archived = 0 AND cwd = ? AND created_at_ms BETWEEN ? AND ?
                AND originator IN ('codex-tui', 'chatterbox') AND source IN ('cli', 'vscode')
                AND (thread_source IS NULL OR thread_source = 'user')
                AND attached_thread_parent_id IS NULL
            LIMIT 2
            """, values: [.text(cwd), .integer((start - 1) * 1000), .integer((start + 8) * 1000)]) {
                (id: $0.text(0), createdAt: Double($0.integer(1)) / 1000)
            }
        guard let rows, rows.count == 1, let candidate = rows.first, let id = candidate.id,
              UUID(uuidString: id) != nil else { return nil }
        let possibleOwners = group.filter {
            if let explicit = $0.sessionID { return explicit == id }
            return $0.workingDirectory == cwd && matchesLaunch(at: $0.process.seconds, createdAt: candidate.createdAt)
        }
        return possibleOwners.count == 1 && possibleOwners.first?.process == terminal.process ? id : nil
    }

    private static func observation(for id: String, in history: SQLiteReadOnly) -> CodexObservation? {
        guard let rows = history.read("""
            SELECT turn_id, status, COALESCE(completed_at, started_at, 0)
            FROM thread_turns
            WHERE thread_id = ?
            ORDER BY rollout_ordinal DESC
            LIMIT 1
            """, values: [.text(id)], map: { ($0.text(0), $0.text(1), $0.integer(2)) }),
            let (turnID, state, epoch) = rows.first, let turnID else { return nil }

        let activity: Activity
        var tool: ToolActivity?
        switch state {
        case "completed", "interrupted": activity = .ready
        case "failed": activity = .error
        case "inProgress", "in_progress":
            let kinds = history.read("""
                SELECT item_type
                FROM thread_items
                WHERE thread_id = ? AND turn_id = ? AND completed_at_ms IS NULL AND started_at_ms IS NOT NULL
                    AND item_type IN ('commandExecution', 'fileChange', 'mcpToolCall', 'dynamicToolCall', 'webSearch', 'collabAgentToolCall')
                ORDER BY started_at_ms DESC
                LIMIT 1
                """, values: [.text(id), .text(turnID)], map: { $0.text(0) })
            switch kinds?.first ?? nil {
            case "commandExecution": tool = ToolActivity(name: "Bash", path: nil)
            case "fileChange": tool = ToolActivity(name: "Edit", path: nil)
            case "webSearch": tool = ToolActivity(name: "WebSearch", path: nil)
            case "collabAgentToolCall": tool = ToolActivity(name: "Agent", path: nil)
            default: break
            }
            activity = kinds?.isEmpty == false ? .tool : .working
        default: return nil
        }
        return CodexObservation(sessionID: id, activity: activity, updatedAt: Double(epoch), tool: tool,
                                lastWork: lastWork(for: id, in: history))
    }

    private static func lastWork(for id: String, in history: SQLiteReadOnly) -> LastWork? {
        let rows = history.read("""
            SELECT substr(json_extract(i.item_json, '$.text'), 1, 4096), i.completed_at_ms
            FROM thread_turns t JOIN thread_items i ON i.thread_id = t.thread_id AND i.turn_id = t.turn_id
            WHERE t.thread_id = ? AND t.status = 'completed' AND i.item_type = 'agentMessage'
                AND i.completed_at_ms IS NOT NULL AND json_valid(i.item_json)
                AND COALESCE(json_extract(i.item_json, '$.phase'), 'final_answer') = 'final_answer'
            ORDER BY t.rollout_ordinal DESC, i.rollout_ordinal DESC
            LIMIT 4
            """, values: [.text(id)]) { ($0.text(0), $0.integer(1)) }
        return rows?.lazy.compactMap { text, modified in
            text.flatMap { LastWork(reply: $0, completedAt: Double(modified) / 1000) }
        }.first
    }
}

private final class SQLiteReadOnly {
    enum Value {
        case text(String)
        case integer(Int64)
    }

    struct Row {
        let statement: OpaquePointer
        func text(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }
        func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    }

    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init?(_ file: URL) {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(file.path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            return nil
        }
        handle = connection
        sqlite3_busy_timeout(connection, 50)
    }

    deinit { sqlite3_close(handle) }

    static func newest(prefix: String, at directory: URL) -> SQLiteReadOnly? {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let versions = files.compactMap { file -> (Int, URL)? in
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "sqlite", name.hasPrefix(prefix),
                  let version = Int(name.dropFirst(prefix.count)) else { return nil }
            return (version, file)
        }
        guard let latest = versions.max(by: { $0.0 < $1.0 }) else { return nil }
        return SQLiteReadOnly(latest.1)
    }

    func read<T>(_ sql: String, values: [Value], map: (Row) -> T) -> [T]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .integer(let number): result = sqlite3_bind_int64(statement, index, number)
            }
            guard result == SQLITE_OK else { return nil }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(map(Row(statement: statement)))
            case SQLITE_DONE: return rows
            default: return nil
            }
        }
    }
}
