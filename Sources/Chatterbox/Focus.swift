import AppKit
import ApplicationServices
import Foundation
import OSLog

extension Host {
    var focusBundleIdentifiers: [String] {
        [bundleID, self == .code ? "com.microsoft.VSCodeInsiders" : nil].compactMap { $0 }
    }
}

private struct EditorRequest: Encodable {
    let id: UUID
    let kind: String
    let target: UUID?
    let workspace: String?
    let timestamp: TimeInterval
}

private struct EditorReply: Decodable {
    let id: UUID
    let accepted: Bool
}

enum Focus {
    private static let logger = Logger(subsystem: "local.chatterbox.app", category: "focus")

    private struct ScriptResult {
        let succeeded: Bool
        let output: String
        let failure: String
    }

    static func isLive(_ route: ChatRoute) -> Bool {
        guard let process = LocalProcess(route.identity.pid), process.identity == route.identity,
              !process.isZombie else { return false }
        if case .terminal(_, let tty) = route.destination { return process.controlsTerminal(at: tty) }
        return route.destination != .unavailable
    }

    static func perform(_ destination: Destination) async -> String? {
        switch destination {
        case .unavailable:
            return "This chat has no verified focus target."
        case .host(let host):
            let focused = await MainActor.run { activate(host) }
            return focused ? nil : "\(host.rawValue) is no longer running."
        case .terminal(let host, let tty):
            return await terminal(host, tty: tty)
        case .editor(let window, let target):
            return await editor(window, kind: "route", target: target)
        case .claudeEditor(let window, let session, let workspace):
            return await editor(window, kind: "claude", target: session, workspace: workspace)
        case .editorWindow(let window):
            return await editor(window, kind: "window")
        }
    }

    @MainActor private static func activate(_ host: Host) -> Bool {
        host.focusBundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .first?.activate(options: []) ?? false
    }

    static func selectedTerminal(_ host: Host, pid: pid_t, appURL: URL, askPermission: Bool) async -> String? {
        let descriptor = NSAppleEventDescriptor(processIdentifier: pid)
        let eventClass = AEEventClass(kAECoreSuite)
        let eventID = AEEventID(kAEGetData)
        guard let target = descriptor.aeDesc,
              withExtendedLifetime(descriptor, { AEDeterminePermissionToAutomateTarget(target, eventClass,
                                                                                       eventID, askPermission) }) == noErr else { return nil }

        if let property = terminalTTYProperty(for: host) {
            let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID, targetDescriptor: descriptor,
                                              returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(property, forKeyword: AEKeyword(keyDirectObject))
            if let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 0.7),
               let tty = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
               tty.hasPrefix("/dev/") { return tty }
        }

        guard let result = try? await runTerminalScript(host, tty: "", appURL: appURL),
              result.succeeded, result.output.hasPrefix("/dev/") else { return nil }
        return result.output
    }

    private static func terminalTTYProperty(for host: Host) -> NSAppleEventDescriptor? {
        let root = NSAppleEventDescriptor.null()
        let properties: [String]
        var object = root
        switch host {
        case .terminal:
            guard let frontWindow = objectSpecifier(classCode: "cwin", form: "indx", key: .init(int32: 1),
                                                    parent: root) else { return nil }
            object = frontWindow
            properties = ["tcnt", "ttty"] // selected tab, tty
        case .iterm:
            properties = ["Crwn", "Wcsn", "Stty"] // current window, current session, tty
        case .ghostty:
            properties = ["GFWn", "GWsT", "GTfT", "Gtty"] // front window, selected tab, focused terminal, tty
        default: return nil
        }
        for property in properties {
            guard let next = objectSpecifier(classCode: "prop", form: "prop", key: .init(typeCode: fourCC(property)),
                                             parent: object) else { return nil }
            object = next
        }
        return object
    }

    private static func objectSpecifier(classCode: String, form: String, key: NSAppleEventDescriptor,
                                        parent: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(.init(typeCode: fourCC(classCode)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(.init(enumCode: fourCC(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(parent, forKeyword: AEKeyword(keyAEContainer))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier))
    }

    private static func fourCC(_ code: String) -> OSType {
        code.utf8.reduce(0) { $0 << 8 | OSType($1) }
    }

    private static func terminal(_ host: Host, tty: String) async -> String? {
        let appURL = await MainActor.run {
            host.bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.bundleURL }
        }
        guard let appURL else { return "\(host.rawValue) is no longer running." }
        do {
            guard let result = try await runTerminalScript(host, tty: tty, appURL: appURL) else {
                return "The \(host.rawValue) focus script is missing."
            }
            if result.succeeded, result.output == "true" { return nil }
            if result.failure.contains("-1743") {
                return "Allow Chatterbox to control \(host.rawValue) in System Settings › Privacy & Security › Automation."
            }
            logger.error("Terminal focus failed")
            return "Couldn’t select the chat in \(host.rawValue). The window or tab may have changed."
        } catch {
            logger.error("Could not run the terminal focus script")
            return "Couldn’t run the \(host.rawValue) focus script."
        }
    }

    private static func runTerminalScript(_ host: Host, tty: String, appURL: URL) async throws -> ScriptResult? {
        guard let script = Bundle.module.url(forResource: host.rawValue, withExtension: "applescript", subdirectory: "Focus")
        else { return nil }
        let template = try String(contentsOf: script, encoding: .utf8)
        let literal = appURL.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = template.replacingOccurrences(of: "{{APP_PATH}}", with: literal)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-", tty, appURL.path]
        let input = Pipe()
        let output = Pipe()
        let error = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        try process.run()
        defer { try? input.fileHandleForWriting.close() }
        try input.fileHandleForWriting.write(contentsOf: Data(source.utf8))
        try input.fileHandleForWriting.close()
        let status = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
            }
        }
        return ScriptResult(succeeded: status == 0,
                            output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                            failure: String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private static func editor(_ window: UUID, kind: String, target: UUID? = nil,
                               workspace: String? = nil) async -> String? {
        let id = UUID()
        let filename = id.uuidString.lowercased() + ".json"
        let request = LocalData.folder("requests").appendingPathComponent(window.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(filename)
        let reply = LocalData.folder("replies").appendingPathComponent(filename)
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: reply)
        }
        do {
            try LocalData.write(EditorRequest(id: id, kind: kind, target: target, workspace: workspace,
                                              timestamp: Date().timeIntervalSince1970), to: request)
        } catch {
            return "Couldn’t send the focus request to VS Code."
        }
        for _ in 0..<30 {
            if let response = LocalData.read(EditorReply.self, at: reply), response.id == id {
                return response.accepted ? nil : "VS Code couldn’t reveal this chat."
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return "The VS Code companion didn’t respond. Check that it is enabled in the owning window."
    }
}
