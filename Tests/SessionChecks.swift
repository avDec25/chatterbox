import Foundation
import SQLite3

@main
struct SessionChecks {
    static func main() {
        let checks = Self()
        checks.activityUsesStatusOnlyWhenEventEstablishesIt()
        checks.codexKeepsPendingPromptUntilTurnEnds()
        checks.codexUsesLivePromptStatusAheadOfTurnHistory()
        checks.toolPayloadProvidesOnlyTheVisibleOperation()
        checks.launcherSkipsNoninteractiveCommandsAndReadsResumeIdentity()
        checks.claudeLiveStateDistinguishesPromptsAndClearsThem()
        checks.claudeProcessStartSupportsSingleDigitDatePadding()
        checks.processIdentityMatchesCurrentProcess()
        checks.distinctConversationsCanShareProjectAndProvider()
        checks.codexMatchesTurnActivityWithoutGuessingBetweenTerminals()
        checks.claudeSummarizesTheLastCompletedReply()
        checks.focusMatchesExactlyOneChatInTheSameHost()
        print("12 session checks passed")
    }

    func activityUsesStatusOnlyWhenEventEstablishesIt() {
        precondition(Activity.hook("PermissionRequest", notification: nil) == .approval)
        precondition(Activity.hook("Notification", notification: "permission_prompt") == .approval)
        precondition(Activity.hook("Notification", notification: "elicitation_dialog") == .waiting)
        precondition(Activity.hook("PreToolUse", notification: nil, toolName: "AskUserQuestion") == .waiting)
        precondition(Activity.hook("PreToolUse", notification: nil, toolName: "request_user_input") == .waiting)
        precondition(Activity.hook("PermissionRequest", notification: nil, toolName: "AskUserQuestion") == .waiting)
        precondition(Activity.hook("PreToolUse", notification: nil, toolName: "ExitPlanMode") == .approval)
        precondition(Activity.hook("Elicitation", notification: nil) == .waiting)
        precondition(Activity.hook("ElicitationResult", notification: nil) == .working)
        precondition(Activity.hook("Interrupt", notification: nil) == .ready)
        precondition(Activity.hook("PostToolUseFailure", notification: nil) == .working)
        precondition(Activity.hook("Stop", notification: nil) == .ready)
        precondition(Activity.hook("Notification", notification: "idle_prompt") == nil)
        precondition(Activity.hook("TeammateIdle", notification: nil) == nil)
    }

    func codexKeepsPendingPromptUntilTurnEnds() {
        let process = ProcessIdentity(pid: 123, seconds: 100, microseconds: 0)
        let session = "252a1b05-f54c-468c-8b2a-529ef1b8f85a"
        for activity in [Activity.approval, .waiting] {
            let record = HookRecord(process: process, provider: .codex, session: session, project: nil,
                                    activity: activity, timestamp: 105.5, ended: false, transcript: nil, tool: nil)
            precondition(!record.prefersCodexObservation(.init(sessionID: session, activity: .working,
                                                               updatedAt: 106, tool: nil)))
            precondition(!record.prefersCodexObservation(.init(sessionID: session, activity: .ready,
                                                               updatedAt: 105, tool: nil)))
            precondition(record.prefersCodexObservation(.init(sessionID: session, activity: .ready,
                                                              updatedAt: 107, tool: nil)))
        }
    }

    func codexUsesLivePromptStatusAheadOfTurnHistory() {
        let session = "252a1b05-f54c-468c-8b2a-529ef1b8f85a"
        let process = ProcessIdentity(pid: 123, seconds: 100, microseconds: 0)
        let hook = HookRecord(process: process, provider: .codex, session: session, project: nil,
                              activity: .approval, timestamp: 106, ended: false, transcript: nil, tool: nil)
        var observation = CodexObservation(sessionID: session, activity: .working, updatedAt: 105, tool: nil)
        observation.liveStatus = CodexLiveStatus(status: ["type": "active", "activeFlags": ["waitingOnApproval"]])
        precondition(observation.effectiveActivity == .approval && hook.prefersCodexObservation(observation))
        observation.liveStatus = CodexLiveStatus(status: ["type": "active", "activeFlags": ["waitingOnUserInput"]])
        precondition(observation.effectiveActivity == .waiting)
        observation.liveStatus = CodexLiveStatus(status: ["type": "active", "activeFlags": [String]()])
        precondition(observation.effectiveActivity == .working && hook.prefersCodexObservation(observation))
        observation.liveStatus = CodexLiveStatus(status: ["type": "notLoaded"])
        precondition(observation.liveStatus == nil && !hook.prefersCodexObservation(observation))
    }

    func toolPayloadProvidesOnlyTheVisibleOperation() {
        let payload = Data(#"{"session_id":"252a1b05-f54c-468c-8b2a-529ef1b8f85a","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/Private/Project/Settings.swift","new_string":"private fixture"}}"#.utf8)
        guard let input = try? JSONDecoder().decode(HookInput.self, from: payload), let tool = input.tool else {
            preconditionFailure("Edit payload lacked a displayable tool")
        }
        precondition(tool.action == "Editing Settings.swift")
        precondition(tool.subject == "Edit · Settings.swift")
        precondition(ToolActivity(name: "Bash", path: nil)?.subject == "Shell command")
        precondition(ToolActivity(name: "echo hidden", path: nil) == nil)
        let opaquePayload = Data(#"{"session_id":"252a1b05-f54c-468c-8b2a-529ef1b8f85a","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":["opaque payload"]}"#.utf8)
        precondition((try? JSONDecoder().decode(HookInput.self, from: opaquePayload))?.tool?.subject == "Shell command")
    }

    func launcherSkipsNoninteractiveCommandsAndReadsResumeIdentity() {
        let id = "252a1b05-f54c-468c-8b2a-529ef1b8f85a"
        precondition(LaunchContext(arguments: ["-m", "example", "resume", id]).isInteractive(.codex))
        precondition(!LaunchContext(arguments: ["-m", "example", "exec"]).isInteractive(.codex))
        precondition(!LaunchContext(arguments: ["--print"]).isInteractive(.claude))
        precondition(LaunchContext(arguments: ["resume", id]).explicitID(.codex) == id)
        precondition(LaunchContext(arguments: ["--resume", id, "--fork-session"]).explicitID(.claude) == nil)
    }

    func claudeLiveStateDistinguishesPromptsAndClearsThem() {
        let session = UUID(uuidString: "252a1b05-f54c-468c-8b2a-529ef1b8f85a")!
        let process = ProcessIdentity(pid: 123, seconds: 100, microseconds: 0)
        let approvalHook = HookRecord(process: process, provider: .claude,
                                      session: session.uuidString.lowercased(), project: nil, activity: .approval,
                                      timestamp: 105, ended: false, transcript: nil, tool: nil)
        let cases: [(String, String?, Double, Activity, Bool)] = [
            ("waiting", "permission prompt", 106_000, .approval, true),
            ("waiting", "sandbox request", 106_000, .approval, true),
            ("waiting", "input needed", 106_000, .waiting, true),
            ("waiting", "dialog open", 106_000, .approval, true),
            ("busy", nil, 104_000, .working, false),
            ("busy", nil, 107_000, .working, true),
            ("idle", nil, 108_000, .ready, true),
        ]
        for (status, reason, timestamp, expected, preferLive) in cases {
            let presence = ClaudePresence(pid: 123, procStart: nil, pidDomain: "darwin", sessionId: session,
                                          kind: "interactive", entrypoint: "cli", cwd: nil, status: status,
                                          waitingFor: reason, startedAt: nil, statusUpdatedAt: timestamp)
            let activity = presence.activity(at: 110, hook: approvalHook)
            precondition(activity == expected)
            precondition(presence.prefersLiveStatus(activity, over: approvalHook) == preferLive)
        }
        let json = Data(#"{"pid":123,"sessionId":"252a1b05-f54c-468c-8b2a-529ef1b8f85a","status":"waiting","waitingFor":"permission prompt","statusUpdatedAt":106000}"#.utf8)
        let decoded = try! JSONDecoder().decode(ClaudePresence.self, from: json)
        precondition(decoded.activity(at: 110, hook: nil) == .approval)
    }

    func claudeProcessStartSupportsSingleDigitDatePadding() {
        let single = ClaudePresence.startDate("Mon Dec  7 12:53:00 2026")
        let compact = ClaudePresence.startDate("Mon Dec 7 12:53:00 2026")
        precondition(single != nil && single == compact)
        precondition(ClaudePresence.startDate("unparseable") == nil)
    }

    func processIdentityMatchesCurrentProcess() {
        guard let current = LocalProcess(getpid()) else { preconditionFailure("Current process missing") }
        precondition(current.identity.pid == getpid())
        precondition(current.identity.seconds <= UInt64(Date().timeIntervalSince1970))
        precondition(current.uid == getuid())
        precondition(current.executable != nil)
    }

    func distinctConversationsCanShareProjectAndProvider() {
        let identity = ProcessIdentity(pid: 123, seconds: 1, microseconds: 1)
        let original = ChatRoute(identity: identity, destination: .terminal(.iterm, "/dev/ttys002"),
                                 activity: .working, updatedAt: 1, project: "Same Project", host: .iterm)
        let next = ChatRoute(identity: identity, destination: .terminal(.iterm, "/dev/ttys003"),
                             activity: .ready, updatedAt: 2, project: "Same Project", host: .iterm)
        let chats = Chat.assemble([("claude:1", .claude, original), ("claude:1", .claude, next),
                                   ("claude:2", .claude, original)])
        precondition(chats.count == 2)
        precondition(chats.first { $0.id == "claude:1" }?.primary.destination == next.destination)
        precondition(chats.first { $0.id == "claude:2" }?.activity == .working)
    }

    func codexMatchesTurnActivityWithoutGuessingBetweenTerminals() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state_5.sqlite")
        let historyURL = directory.appendingPathComponent("thread_history_1.sqlite")
        let id = "252a1b05-f54c-468c-8b2a-529ef1b8f85a"
        writeFixture(stateURL, sql: """
            CREATE TABLE threads (id TEXT, cwd TEXT, created_at_ms INTEGER, archived INTEGER, originator TEXT,
                source TEXT, thread_source TEXT, attached_thread_parent_id TEXT);
            INSERT INTO threads VALUES ('\(id)', '/project', 103000, 0, 'codex-tui', 'vscode', 'user', NULL);
            INSERT INTO threads VALUES ('editor', '/project', 103000, 0, 'codex_vscode', 'vscode', 'user', NULL);
            INSERT INTO threads VALUES ('guardian', '/project', 103000, 0, 'codex-tui', 'cli', 'guardian_review', NULL);
            """)
        writeFixture(historyURL, sql: """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT,
                started_at INTEGER, completed_at INTEGER, rollout_ordinal INTEGER);
            CREATE TABLE thread_items (thread_id TEXT, turn_id TEXT, item_type TEXT,
                started_at_ms INTEGER, completed_at_ms INTEGER, rollout_ordinal INTEGER, item_json TEXT);
            INSERT INTO thread_turns VALUES ('\(id)', 'prior', 'completed', 103, 104, 1);
            INSERT INTO thread_turns VALUES ('\(id)', 'turn', 'inProgress', 105, NULL, 2);
            INSERT INTO thread_items VALUES ('\(id)', 'prior', 'agentMessage', 103000, 104000, 1,
                '{"phase":"final_answer","text":"Updated the session tracking tests."}');
            INSERT INTO thread_items VALUES ('\(id)', 'turn', 'agentMessage', 105000, 105005, 2,
                '{"phase":"commentary","text":"I will inspect the logs."}');
            INSERT INTO thread_items VALUES ('\(id)', 'turn', 'commandExecution', 106000, NULL, 3, '{}');
            """)
        let process = ProcessIdentity(pid: 123, seconds: 100, microseconds: 0)
        let terminal = CodexTerminal(process: process, workingDirectory: "/project", directory: directory,
                                     sessionID: nil, canMatchLaunch: true)
        var scanner = CodexActivity()
        let observation = scanner.scan([terminal])[process]
        precondition(observation?.activity == .tool && observation?.tool?.subject == "Shell command")
        precondition(observation?.lastWork?.text == "Updated the session tracking tests.")
        let other = CodexTerminal(process: ProcessIdentity(pid: 124, seconds: 102, microseconds: 0),
                                  workingDirectory: "/project", directory: directory, sessionID: nil, canMatchLaunch: true)
        var unseeded = CodexActivity()
        precondition(unseeded.scan([terminal, other]).isEmpty)
        writeFixture(stateURL, sql: "UPDATE threads SET originator = 'chatterbox' WHERE id = '\(id)';")
        precondition(unseeded.scan([terminal, other]).isEmpty)
        precondition(unseeded.scan([terminal])[process]?.activity == .tool)
        let resumed = CodexTerminal(process: process, workingDirectory: "/different-project", directory: directory,
                                    sessionID: id, canMatchLaunch: false)
        writeFixture(historyURL, sql: """
            UPDATE thread_turns SET status = 'completed', completed_at = 110 WHERE turn_id = 'turn';
            INSERT INTO thread_items VALUES ('\(id)', 'turn', 'agentMessage', 109000, 110000, 4,
                '{"phase":"final_answer","text":"Fixed the log reader and verified the retry."}');
            """)
        let start = SuspendingClock.now
        try! FileManager.default.removeItem(at: stateURL)
        let ready = scanner.scan([resumed], now: start)[process]
        precondition(ready?.activity == .ready)
        precondition(ready?.lastWork?.text == "Fixed the log reader and verified the retry.")

        let missingHistory = directory.appendingPathComponent("unavailable.sqlite")
        try! FileManager.default.moveItem(at: historyURL, to: missingHistory)
        let waking = CodexTerminal(process: process, workingDirectory: nil, directory: directory,
                                   sessionID: nil, canMatchLaunch: false)
        let recovery = scanner.scan([waking], now: start.advanced(by: .seconds(2)))[process]
        precondition(recovery?.sessionID == id && recovery?.activity == .ready)
        precondition(recovery?.lastWork == ready?.lastWork)

        let stale = scanner.scan([waking], now: start.advanced(by: .seconds(61)))[process]
        precondition(stale?.sessionID == id && stale?.activity == .unknown)
        precondition(stale?.lastWork == ready?.lastWork)

        try! FileManager.default.moveItem(at: missingHistory, to: historyURL)
        precondition(scanner.scan([waking], now: start.advanced(by: .seconds(62)))[process]?.activity == .ready)

        let recycled = CodexTerminal(process: ProcessIdentity(pid: process.pid, seconds: 200, microseconds: 0),
                                     workingDirectory: nil, directory: directory, sessionID: nil, canMatchLaunch: false)
        precondition(scanner.scan([recycled]).isEmpty)
        precondition(scanner.scan([waking]).isEmpty)
    }

    func claudeSummarizesTheLastCompletedReply() {
        let id = "252a1b05-f54c-468c-8b2a-529ef1b8f85a"
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent("projects/-work-project")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = directory.appendingPathComponent(id + ".jsonl")
        let reply = "### Summary\n- Fixed **session routing**.\n```sh\nprivate command\n```"

        func entry(_ type: String, _ text: String, stop: String, sidechain: Bool = false) -> Data {
            try! JSONSerialization.data(withJSONObject: ["type": type, "sessionId": id, "isSidechain": sidechain,
                "message": ["stop_reason": stop, "content": [["type": "text", "text": text]]]])
        }
        var transcript = Data()
        for row in [entry("assistant", reply, stop: "end_turn"), entry("user", "A new prompt", stop: "end_turn"),
                    entry("assistant", "In progress", stop: "tool_use"),
                    entry("assistant", "Subagent output", stop: "end_turn", sidechain: true)] {
            transcript.append(row)
            transcript.append(10)
        }
        try! transcript.write(to: file)
        let summary = ClaudeLastWork.read(session: id, home: home, workspace: "/work/project")
        precondition(summary?.text == "Fixed session routing.")
        precondition(ClaudeLastWork.read(session: UUID().uuidString, home: home, transcript: file.path) == nil)
        precondition((LastWork(reply: String(repeating: "short phrase ", count: 50), completedAt: 0)?.text.count ?? 0) <= 160)
    }

    private func writeFixture(_ file: URL, sql: String) {
        var database: OpaquePointer?
        precondition(sqlite3_open(file.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    func focusMatchesExactlyOneChatInTheSameHost() {
        let first: Destination = .terminal(.iterm, "/dev/ttys002")
        let second: Destination = .terminal(.iterm, "/dev/ttys003")
        let identity = ProcessIdentity(pid: 123, seconds: 1, microseconds: 1)
        func chat(_ id: String, _ destination: Destination) -> Chat {
            Chat(id: id, provider: .claude, routes: [ChatRoute(identity: identity, destination: destination,
                activity: .ready, updatedAt: 0, project: nil, host: .iterm)])
        }
        let chats = [chat("first", first), chat("second", second)]
        precondition(Chat.focusedID(at: first, in: chats) == "first")
        precondition(Chat.focusedID(at: second, in: chats) == "second")
        precondition(Chat.focusedID(at: .host(.iterm), in: chats) == nil)
        precondition(Chat.focusedID(at: first, in: chats + [chat("duplicate", first)]) == nil)
    }
}
