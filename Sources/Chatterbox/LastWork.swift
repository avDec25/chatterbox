import Foundation

struct LastWork: Equatable {
    let text: String
    let completedAt: TimeInterval

    init?(reply: String, completedAt: TimeInterval) {
        var fence: String?
        var lines: [String] = []
        for line in reply.prefix(4096).split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let delimiter = ["```", "~~~"].first(where: { text.hasPrefix($0) }) {
                if fence == delimiter { fence = nil }
                else if fence == nil { fence = delimiter }
                continue
            }
            guard fence == nil, !text.hasPrefix("#"), !text.hasPrefix(">") else { continue }
            text = text.replacingOccurrences(of: #"^([-*+] |\d+[.)] )"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"!?\[([^\]]*)\]\([^\n)]*\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
            text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty, text != "---",
                  !["summary", "summary:", "changes", "changes:", "result", "result:"].contains(text.lowercased())
            else { continue }
            lines.append(text)
            if lines.joined(separator: " ").count >= 160 { break }
        }

        let text = lines.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        if text.count > 160 {
            let prefix = text.prefix(159)
            if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) > 100 {
                self.text = String(prefix[..<space]) + "…"
            } else {
                self.text = String(prefix) + "…"
            }
        } else {
            self.text = text
        }
        self.completedAt = completedAt
    }
}

enum ClaudeLastWork {
    private struct TranscriptEntry: Decodable {
        struct Message: Decodable {
            struct Block: Decodable {
                let type: String
                let text: String?
            }
            let stop_reason: String?
            let content: [Block]
        }
        let type: String
        let sessionId: UUID?
        let timestamp: String?
        let isSidechain: Bool?
        let message: Message?
    }

    private final class CachedResult {
        let size: Int
        let modified: Date
        let work: LastWork?

        init(size: Int, modified: Date, work: LastWork?) {
            self.size = size
            self.modified = modified
            self.work = work
        }
    }

    private static let cache: NSCache<NSURL, CachedResult> = {
        let cache = NSCache<NSURL, CachedResult>()
        cache.countLimit = 64
        return cache
    }()

    static func home(_ environment: [String: String]) -> URL {
        if let directory = environment["CLAUDE_CONFIG_DIR"], directory.hasPrefix("/") {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }

    static func read(session id: String?, home: URL, workspace: String? = nil, transcript: String? = nil) -> LastWork? {
        guard let id, let session = UUID(uuidString: id) else { return nil }
        let filename = session.uuidString.lowercased() + ".jsonl"
        let projects = home.appendingPathComponent("projects", isDirectory: true).resolvingSymlinksInPath()
        var candidates: [URL] = []
        if let transcript, transcript.hasPrefix("/") {
            let file = URL(fileURLWithPath: transcript).resolvingSymlinksInPath()
            if file.lastPathComponent == filename,
               file.deletingLastPathComponent().deletingLastPathComponent().path == projects.path {
                candidates.append(file)
            }
        }
        if let workspace {
            let slug = workspace.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
            candidates.append(projects.appendingPathComponent(String(slug), isDirectory: true).appendingPathComponent(filename))
        }
        if let file = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            return read(file: file, session: session)
        }
        let directories = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil,
                                                                        options: [.skipsHiddenFiles])) ?? []
        let matches = directories.map { $0.appendingPathComponent(filename) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard matches.count == 1, let file = matches.first else { return nil }
        return read(file: file, session: session)
    }

    private static func read(file: URL, session: UUID) -> LastWork? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                                               .contentModificationDateKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let key = file as NSURL
        let previous = cache.object(forKey: key)
        if let previous, previous.size == size, previous.modified == modified { return previous.work }

        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let maximumBytes = 512 * 1024
        let start = max(0, size - maximumBytes)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil,
              let data = try? handle.read(upToCount: maximumBytes) else { return nil }
        let lines = data.split(separator: 10)
        let completeLines = start == 0 ? lines[...] : lines.dropFirst()
        let decoder = JSONDecoder()
        var work: LastWork?
        for line in completeLines.reversed() {
            guard let row = try? decoder.decode(TranscriptEntry.self, from: Data(line)),
                  row.type == "assistant", row.sessionId == session, row.isSidechain != true,
                  let message = row.message, ["end_turn", "stop_sequence"].contains(message.stop_reason ?? "")
            else { continue }
            let text = message.content.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
            guard !text.isEmpty else { continue }
            let timestamp = row.timestamp.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) }
            work = LastWork(reply: text, completedAt: (timestamp ?? modified).timeIntervalSince1970)
            if work != nil { break }
        }
        if work == nil, let previous, size > previous.size { work = previous.work }
        cache.setObject(CachedResult(size: size, modified: modified, work: work), forKey: key)
        return work
    }
}
