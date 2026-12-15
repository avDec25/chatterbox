import AppKit
import ApplicationServices

enum CurrentChatFocus {
    struct Window: Equatable {
        let number: CGWindowID
        let frame: CGRect
    }

    static func host(for bundle: String?) -> Host? {
        guard let bundle else { return nil }
        return [Host.terminal, .iterm, .ghostty, .code].first {
            $0.focusBundleIdentifiers.contains(bundle)
        }
    }

    @MainActor static func frontWindow(of app: NSRunningApplication) -> Window? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let primary = NSScreen.screens.first,
              let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }

        // WindowServer lists on-screen windows from front to back.
        for entry in entries {
            guard (entry[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let number = entry[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 80, rect.height >= 60 else { continue }
            let frame = CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
            return Window(number: number, frame: frame)
        }
        return nil
    }

    static func editorSelection(appPID: pid_t, askPermission: Bool) -> Destination? {
        if askPermission {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        let now = Date().timeIntervalSince1970
        let processes = LocalProcess.snapshot()
        let editors = EditorWindow.active(in: processes, now: now).filter { editor in
            guard editor.focused == true, now - editor.timestamp <= 2,
                  let owner = processes[editor.pid] else { return false }
            return ancestors(of: owner, in: processes).contains { $0.identity.pid == appPID }
        }
        guard editors.count == 1, let editor = editors.first else { return nil }

        if let terminal = editor.activeTerminal, terminalHasKeyboardFocus(appPID) {
            return .editor(editor.id, terminal)
        }
        if let thread = editor.focusedThread, editor.threads.contains(where: { $0.id == thread }) {
            return .editor(editor.id, thread)
        }
        return nil
    }

    private static func terminalHasKeyboardFocus(_ pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        // The VS Code companion supplies the pane identity. Accessibility confirms
        // the pane's terminal input actually has keyboard focus.
        let element = value as! AXUIElement
        var classes: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &classes) == .success,
           (classes as? [String])?.contains("xterm-helper-textarea") == true { return true }
        for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
            var label: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &label) == .success,
               let label = label as? String, label.lowercased().contains("terminal input") {
                return true
            }
        }
        return false
    }
}
