import AppKit
import QuartzCore

@MainActor
final class WindowFocusPulse {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private let outline = NSView()
    private var task: Task<Void, Never>?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.level = .floating
        outline.wantsLayer = true
        panel.contentView = outline
    }

    func show(for destination: Destination) {
        switch destination {
        case .terminal(let host, _), .host(let host): show(forApplications: host.focusBundleIdentifiers)
        case .editor, .claudeEditor, .editorWindow: show(forApplications: Host.code.focusBundleIdentifiers)
        case .unavailable: break
        }
    }

    func show(forApplications identifiers: [String]) {
        task?.cancel()
        panel.orderOut(nil)
        guard !identifiers.isEmpty else { return }
        task = Task {
            // Wait for both AppKit activation and WindowServer ordering to settle.
            var previous: CurrentChatFocus.Window?
            for _ in 0..<20 {
                if Task.isCancelled { return }
                let current = focusedWindow(for: identifiers)
                if let current, current == previous {
                    await flash(current, for: identifiers)
                    return
                }
                previous = current
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }

    private func focusedWindow(for identifiers: [String]) -> CurrentChatFocus.Window? {
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              identifiers.contains(bundle) else { return nil }
        return CurrentChatFocus.frontWindow(of: app)
    }

    private func flash(_ window: CurrentChatFocus.Window, for identifiers: [String]) async {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.setFrame(window.frame, display: false)
        let edge = outline.bounds.insetBy(dx: 4, dy: 4)
        let radius: CGFloat = NSScreen.screens.contains { $0.frame == window.frame } ? 2 : 14
        let path = CGPath(roundedRect: edge, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let ring = CAShapeLayer()
        ring.frame = outline.bounds

        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
        for (width, color) in [(7.0, NSColor.black.withAlphaComponent(0.8)),
                               (5.0, NSColor.white.withAlphaComponent(0.95)), (3.0, accent)] {
            let stroke = CAShapeLayer()
            stroke.frame = ring.bounds
            stroke.path = path
            stroke.fillColor = nil
            stroke.strokeColor = color.cgColor
            stroke.lineWidth = width
            ring.addSublayer(stroke)
        }

        outline.layer?.sublayers = [ring]
        panel.orderFrontRegardless()
        if !reduceMotion {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0.15, 1.0, 0.6, 0.0]
            pulse.keyTimes = [0, 0.21, 0.55, 1]
            pulse.duration = 0.84
            ring.opacity = 0
            ring.add(pulse, forKey: "focusPulse")
        }

        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .milliseconds(reduceMotion ? 540 : 880))
        while clock.now < end {
            let next = min(end, clock.now.advanced(by: .milliseconds(90)))
            try? await clock.sleep(until: next, tolerance: .milliseconds(8))
            // A newer cue owns the panel if it cancelled this task.
            guard !Task.isCancelled else { return }
            guard focusedWindow(for: identifiers) == window else { break }
        }
        panel.orderOut(nil)
    }
}
