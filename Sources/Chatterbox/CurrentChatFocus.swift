import AppKit

enum CurrentChatFocus {
    struct Window: Equatable {
        let number: CGWindowID
        let frame: CGRect
    }

    static func host(for bundle: String?) -> Host? {
        guard let bundle else { return nil }
        return [Host.terminal, .iterm, .ghostty].first {
            $0.bundleID == bundle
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
}
