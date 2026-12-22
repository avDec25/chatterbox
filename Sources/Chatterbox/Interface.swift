import AppKit
import OSLog
import QuartzCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ChatList: ObservableObject {
    private static let orderKey = "chatTileOrder"
    private let orderDefaults: UserDefaults?
    private var savedOrder: [String]

    @Published var chats: [Chat] = []
    @Published var focusedID: String?
    @Published var launchAtLoginStatus = SMAppService.mainApp.status
    @Published var alwaysOnTop = UserDefaults.standard.object(forKey: "alwaysOnTop") as? Bool ?? true
    @Published var tileColorScheme: ColorScheme?

    var launchAtStartup: Bool {
        launchAtLoginStatus == .enabled || launchAtLoginStatus == .requiresApproval
    }

    init(orderDefaults: UserDefaults? = .standard) {
        self.orderDefaults = orderDefaults
        savedOrder = orderDefaults?.stringArray(forKey: Self.orderKey) ?? []
    }

    func ordered(_ discovered: [Chat]) -> [Chat] {
        let preferredIDs = savedOrder + chats.map(\.id)
        let positions = Dictionary(preferredIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return discovered.sorted {
            let first = positions[$0.id] ?? Int.max
            let second = positions[$1.id] ?? Int.max
            return first == second ? $0.primary.identity.seconds < $1.primary.identity.seconds
                || ($0.primary.identity.seconds == $1.primary.identity.seconds && $0.id < $1.id) : first < second
        }
    }

    func move(_ id: String, by offset: Int) {
        guard let source = chats.firstIndex(where: { $0.id == id }), chats.indices.contains(source + offset) else { return }
        move(id, relativeTo: chats[source + offset].id, after: offset > 0)
    }

    @discardableResult
    func move(_ id: String, relativeTo targetID: String, after: Bool) -> Bool {
        guard id != targetID,
              let source = chats.firstIndex(where: { $0.id == id }),
              let target = chats.firstIndex(where: { $0.id == targetID }) else { return false }
        let destination = target + (after ? 1 : 0) - (source < target ? 1 : 0)
        guard source != destination else { return true }

        var reordered = chats
        let chat = reordered.remove(at: source)
        reordered.insert(chat, at: destination)
        let ids = reordered.map(\.id)
        let visibleIDs = Set(ids)
        // Keep the saved slots of sessions that are temporarily closed.
        var visibleOrder = ids.makeIterator()
        savedOrder = savedOrder.map { visibleIDs.contains($0) ? (visibleOrder.next() ?? $0) : $0 }
        savedOrder.append(contentsOf: IteratorSequence(visibleOrder))
        orderDefaults?.set(savedOrder, forKey: Self.orderKey)

        let animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : Animation.easeInOut(duration: ChatStack.resizeDuration)
        withAnimation(animation) { chats = reordered }
        return true
    }
}

private struct ChatTileDrag: Codable, Transferable {
    let id: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.chatterbox.chat-tile"))
    }
}

private let versionLabel = "Chatterbox "
    + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "(development build)")
private let readyGreen = Color(red: 0.04, green: 0.49, blue: 0.23)

private extension Activity {
    var isInProgress: Bool { self == .working || self == .tool }

    var symbol: String {
        switch self {
        case .ready: return "checkmark"
        case .working: return "ellipsis"
        case .tool: return "hammer"
        case .waiting: return "bubble.left"
        case .approval: return "lock"
        case .error: return "exclamationmark.triangle"
        case .unknown: return "questionmark"
        }
    }
}

private struct ChatTileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.985 : 1, anchor: .leading)
            .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.06 : 0.16),
                       value: configuration.isPressed)
    }
}

private struct ChatCardLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let tile = subviews.first else { return .zero }
        let availableWidth = min(proposal.width ?? ChatStack.width, ChatStack.width)
        let idealWidth = tile.sizeThatFits(.unspecified).width
        let width = min(availableWidth, max(ChatStack.minimumCardWidth, ceil(idealWidth)))
        let height = tile.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

private struct ChatStatusLine: View {
    let activity: Activity
    let text: String
    let symbolColor: Color
    let secondaryLabel: Color
    let phase: TimeInterval?

    private static let readyBadge = Bundle.module.url(forResource: "ready", withExtension: "png", subdirectory: "Icons")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        if activity.isInProgress {
            WorkingStatusLine(text: text, phase: phase, textColor: secondaryLabel)
        } else {
            HStack(alignment: activity == .ready ? .center : .firstTextBaseline, spacing: 5) {
                statusSymbol.accessibilityHidden(true)
                Text(text).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var statusSymbol: some View {
        if activity == .ready, let readyBadge = Self.readyBadge {
            Image(nsImage: readyBadge)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .padding(0.5)
                .frame(width: 15, height: 15)
        } else {
            Image(systemName: activity.symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(symbolColor)
                .frame(width: 15, height: 12)
        }
    }
}

private struct WorkingStatusLine: View {
    let text: String
    let phase: TimeInterval?
    let textColor: Color
    @Environment(\.colorScheme) private var colorScheme

    private var highlight: Color { colorScheme == .light ? Color(white: 0.08) : .white }
    private var idleDot: Color { colorScheme == .light ? Color(white: 0.53) : .gray.opacity(0.55) }

    private static let blinkDuration = 0.85
    private static let dotPeriod = 1.8

    var body: some View {
        let elapsed = phase ?? 0
        let dotElapsed = elapsed.truncatingRemainder(dividingBy: Self.dotPeriod)
        let blinkProgress = min(dotElapsed / Self.blinkDuration, 1)
        let blink = sin(.pi * blinkProgress)
        let cycleElapsed = elapsed.truncatingRemainder(dividingBy: Self.dotPeriod * 2)
        let shimmerProgress = (cycleElapsed - Self.dotPeriod) / Self.blinkDuration
        return HStack(alignment: .center, spacing: 5) {
            Circle().fill(idleDot)
                .overlay { Circle().fill(highlight.opacity(blink)) }
                .frame(width: 6, height: 6)
                .frame(width: 15, height: 12)
                .accessibilityHidden(true)
            title.foregroundStyle(textColor)
                .overlay {
                    if shimmerProgress > 0 && shimmerProgress < 1 {
                        shimmer(progress: shimmerProgress)
                            .mask(alignment: .topLeading) { title.foregroundStyle(.white) }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    private var title: some View {
        Text(text).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
    }

    private func shimmer(progress: Double) -> LinearGradient {
        let center = -0.24 + 1.48 * progress
        return LinearGradient(colors: [.clear, highlight, .clear],
                              startPoint: UnitPoint(x: center - 0.22, y: 0.5),
                              endPoint: UnitPoint(x: center + 0.22, y: 0.5))
    }
}

private final class ChatCardState: ObservableObject {
    @Published var isHovering = false
    var height: CGFloat = 0
}

private struct ChatCard: View {
    let chat: Chat
    let isFocused: Bool
    let phase: TimeInterval
    let focus: () -> Void
    let move: (String, Bool) -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var cardState = ChatCardState()
    private var hovering: Bool { cardState.isHovering }

    private static let icons: [Provider: NSImage] = Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { provider in
        guard let url = Bundle.module.url(forResource: provider.rawValue, withExtension: "png", subdirectory: "Icons"),
              let image = NSImage(contentsOf: url) else { return nil }
        return (provider, image)
    })

    private var canFocus: Bool { chat.primary.destination != .unavailable }
    private var isLight: Bool { colorScheme == .light }
    private var secondaryLabel: Color {
        if contrast == .increased { return .primary }
        return isLight ? Color(white: 0.28) : .secondary
    }
    private var symbolColor: Color {
        if contrast == .increased && chat.activity != .ready { return .primary }
        switch chat.activity {
        case .ready: return isLight ? readyGreen : Color(nsColor: .systemGreen)
        case .working: return isLight ? Color(red: 0.06, green: 0.32, blue: 0.71) : Color(nsColor: .systemBlue)
        case .tool: return isLight ? Color(red: 0.44, green: 0.22, blue: 0.66) : Color(nsColor: .systemPurple)
        case .waiting, .approval: return isLight ? Color(red: 0.55, green: 0.29, blue: 0.04) : Color(nsColor: .systemOrange)
        case .error: return isLight ? Color(red: 0.66, green: 0.15, blue: 0.20) : Color(nsColor: .systemRed)
        case .unknown: return secondaryLabel
        }
    }
    private var lastSummary: String { chat.lastWork?.text ?? "No summary yet" }
    private let shape = RoundedRectangle(cornerRadius: ChatStack.cornerRadius, style: .continuous)

    var body: some View {
        ChatCardLayout {
            surface
                .help("\(chat.provider.title) · \(chat.primary.host.rawValue)\n\(chat.statusLine)\n\(chat.contextLine)\nLast: \(lastSummary)\n\(chat.primary.destination.action)")
                .accessibilityLabel("\(chat.provider.title), \(isFocused ? "Focused, " : "")\(chat.statusLine), \(chat.contextLine), \(chat.primary.host.rawValue). Last: \(lastSummary)")
                .accessibilityHint(canFocus ? chat.primary.destination.action : "")
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { cardState.height = $0 })
        .draggable(ChatTileDrag(id: chat.id))
        .dropDestination(for: ChatTileDrag.self) { tiles, point in
            guard let tile = tiles.first, cardState.height > 0 else { return false }
            return move(tile.id, point.y >= cardState.height / 2)
        }
        .contentShape(.interaction, shape)
        .onHover { cardState.isHovering = $0 }
    }

    private func decorated<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .clipShape(shape)
            .overlay(alignment: .leading) {
                if chat.activity != .unknown {
                    statusBar.frame(width: 3)
                        .padding(.vertical, 14).padding(.leading, 4)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay {
                if (canFocus && hovering) || isFocused { perimeter }
            }
    }

    private var perimeter: some View {
        let increased = contrast == .increased
        let showHover = !isFocused && canFocus && hovering
        let color: Color = showHover || !isLight ? .white : .black
        let lineWidth: CGFloat = showHover ? 1.5 : (isLight ? 4 : 3) + (increased ? 1 : 0)
        return shape.strokeBorder(color, lineWidth: lineWidth)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var surface: some View {
        if canFocus {
            let button = Button(action: focus) {
                decorated {
                    if #available(macOS 26.0, *) {
                        tileLabel.glassEffect(.regular.interactive(), in: shape)
                    } else {
                        materialLabel
                    }
                }
            }
            .buttonStyle(ChatTileButtonStyle())

            // Keyboard focus can land on a different tile than the active terminal.
            if #available(macOS 14.0, *) {
                button.focusEffectDisabled()
            } else {
                button.focusable(false)
            }
        } else {
            decorated { materialLabel }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
        }
    }

    private var materialLabel: some View {
        tileLabel
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.regularMaterial)
                }
            }
    }

    private var tileLabel: some View {
        label.padding(.horizontal, 13).padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .frame(minHeight: ChatStack.minimumCardHeight)
            .contentShape(shape)
    }

    private var animatedPhase: TimeInterval? { reduceMotion || !chat.activity.isInProgress ? nil : phase }

    private var statusBar: some View {
        Capsule().fill(animatedPhase == nil ? AnyShapeStyle(symbolColor) : AnyShapeStyle(barGradient))
    }

    private var barGradient: LinearGradient {
        let t = ((animatedPhase ?? 0) / 1.6).truncatingRemainder(dividingBy: 1)
        let center = -0.25 + 1.5 * t
        let faded = symbolColor.opacity(isLight ? 0.68 : 0.35)
        func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
        return LinearGradient(stops: [
            .init(color: faded, location: clamp(center - 0.25)),
            .init(color: symbolColor, location: clamp(center)),
            .init(color: faded, location: clamp(center + 0.25)),
        ], startPoint: .top, endPoint: .bottom)
    }

    private var icon: some View {
        Group {
            if let icon = Self.icons[chat.provider] {
                Image(nsImage: icon).resizable().scaledToFit()
                    .brightness(isLight && chat.provider == .claude ? -0.08 : 0)
            } else {
                Image(systemName: "bubble.left").font(.system(size: 21))
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }

    private var relativeAge: String? {
        guard let completed = chat.lastWork?.completedAt, completed > 0 else { return nil }
        let seconds = max(0, Date().timeIntervalSince1970 - completed)
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        default: return "\(Int(seconds / 86400))d"
        }
    }

    private var label: some View {
        HStack(spacing: 8) {
            icon
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(chat.folderLabel)
                        .font(.subheadline.weight(.semibold))
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let age = relativeAge {
                        Text(age)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(secondaryLabel)
                            .fixedSize()
                    }
                }
                .lineLimit(1)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    ChatStatusLine(activity: chat.activity, text: chat.statusLine, symbolColor: symbolColor,
                                   secondaryLabel: secondaryLabel, phase: animatedPhase)
                    Spacer(minLength: 4)
                    if canFocus {
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(secondaryLabel)
                            .opacity(hovering ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    Text(chat.primary.host.rawValue)
                        .font(.caption2)
                        .foregroundStyle(secondaryLabel)
                        .lineLimit(1)
                        .fixedSize()
                }
                if let detail = chat.activityDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(lastSummary)
                    .font(.caption)
                    .foregroundStyle(secondaryLabel)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(contrast == .increased ? 0.12 : (isLight ? 0.08 : 0.06)),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(.top, 3)
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatStack: View {
    static let width: CGFloat = 292
    static let minimumCardWidth: CGFloat = 212
    static let minimumCardHeight: CGFloat = 70
    static let cornerRadius: CGFloat = 18
    static let spacing: CGFloat = 8
    static let inset: CGFloat = 3
    static let resizeDuration: TimeInterval = 0.24

    @ObservedObject var list: ChatList
    let focus: (String) -> Void
    let setLaunchAtStartup: (Bool) -> Void
    let setAlwaysOnTop: (Bool) -> Void
    var contentHeightChanged: (CGFloat) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // One shared clock drives every working tile's animation; paused when nothing is working.
        let animating = !reduceMotion && list.chats.contains { $0.activity.isInProgress }
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !animating)) { tick in
            let phase = tick.date.timeIntervalSinceReferenceDate
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    ForEach(list.chats) { chat in
                        ChatCard(chat: chat, isFocused: chat.id == list.focusedID, phase: phase,
                                 focus: { focus(chat.id) },
                                 move: { list.move($0, relativeTo: chat.id, after: $1) })
                            .contextMenu {
                                Button("Move Up") { list.move(chat.id, by: -1) }
                                    .disabled(chat.id == list.chats.first?.id)
                                Button("Move Down") { list.move(chat.id, by: 1) }
                                    .disabled(chat.id == list.chats.last?.id)
                                Divider()
                                Toggle("Launch at Startup", isOn: Binding(get: { list.launchAtStartup }, set: setLaunchAtStartup))
                                Toggle("Always on Top", isOn: Binding(get: { list.alwaysOnTop }, set: setAlwaysOnTop))
                                Divider()
                                Text(versionLabel)
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Self.inset)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }, action: contentHeightChanged)
            }
            .background(.clear)
        }
        .environment(\.colorScheme, list.tileColorScheme ?? colorScheme)
    }
}

private final class ChatHostingView: NSHostingView<ChatStack> {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Task { [weak self] in
            guard let self else { return }
            let match = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            let scheme: ColorScheme = match == .darkAqua ? .dark : .light
            if rootView.list.tileColorScheme != scheme { rootView.list.tileColorScheme = scheme }
        }
    }
}

@MainActor
final class ChatterboxController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let hooksInstalledKey = "didInstallProviderHooks"
    private static let launchAtLoginPromptKey = "didOfferLaunchAtLogin"
    private let demo: Bool
    private let list: ChatList
    private let discovery = Discovery()
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let focusPulse = WindowFocusPulse()
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private var timer: Timer?
    private var focusTimer: Timer?
    private var mouseMonitor: Any?
    private var mouseFocusTask: Task<Void, Never>?
    private var scanInProgress = false
    private var focusCheckInProgress = false
    private var focusRefreshPending = false
    private var activationRevision = 0
    private var observedWindow: CGWindowID?
    private var lastTrackedApplication: NSRunningApplication?
    private var hidden = UserDefaults.standard.bool(forKey: "hideEyes")
    private var lastError: String?
    private var focusInProgress = false
    private var contentHeight: CGFloat?
    private var targetFrame: NSRect?

    init(demo: Bool) {
        self.demo = demo
        list = ChatList(orderDefaults: demo ? nil : .standard)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let stack = ChatStack(list: list, focus: { [weak self] in self?.focus($0) },
                              setLaunchAtStartup: { [weak self] in self?.setLaunchAtLogin($0) },
                              setAlwaysOnTop: { [weak self] in self?.setAlwaysOnTop($0) },
                              contentHeightChanged: { [weak self] height in
                                  Task { @MainActor in self?.resize(to: height) }
                              })
        let hosting = ChatHostingView(rootView: stack)
        hosting.sizingOptions = []
        panel.contentView = hosting
        status.button?.image = Self.menuBarIcon()
        status.menu = menu
        menu.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(layout),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged),
                                                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged),
                                                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAfterWake),
                                                           name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAfterWake),
                                                           name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAfterWake),
                                                           name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
        if !demo {
            installHooksOnFirstLaunch()
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] _ in
                Task { @MainActor in self?.mouseFocusChanged() }
            }
            focusTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshFocusedChat() }
            }
        }
        scan()
        Task { [weak self] in self?.offerLaunchAtLogin() }
    }

    private static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let icon = NSImage(size: size)
        for name in ["menubar", "menubar@2x"] {
            guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Icons"),
                  let data = try? Data(contentsOf: url),
                  let representation = NSBitmapImageRep(data: data) else { continue }
            representation.size = size
            icon.addRepresentation(representation)
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "Chatterbox"
        return icon
    }

    private func installHooksOnFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: Self.hooksInstalledKey) else { return }
        Task {
            let installed = await Task.detached(priority: .utility) {
                (try? HookInstaller.runScript()) == 0
            }.value
            if installed {
                UserDefaults.standard.set(true, forKey: Self.hooksInstalledKey)
            } else {
                Logger(subsystem: "local.chatterbox.app", category: "hooks").error("Hook installation failed. Run Chatterbox install-hooks in Terminal for details.")
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseFocusTask?.cancel()
        focusTimer?.invalidate()
        timer?.invalidate()
    }

    private func mouseFocusChanged() {
        guard !hidden, !list.chats.isEmpty else { return }
        mouseFocusTask?.cancel()
        mouseFocusTask = Task { [weak self] in
            // Let the host handle the click before reading its selected tab or pane.
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled else { return }
            self?.refreshFocusedChat(urgent: true)
        }
    }

    private func scan() {
        refreshLaunchAtLoginStatus()
        guard !scanInProgress else { return }
        if demo {
            update(Self.examples)
            setFocusedChat(Self.examples.first?.id)
            return
        }
        scanInProgress = true
        Task {
            let chats = await discovery.scan()
            update(chats)
            scanInProgress = false
            refreshFocusedChat()
        }
    }

    @objc private func refreshAfterWake() {
        if !demo { scan() }
    }

    @objc private func foregroundChanged() {
        observedWindow = nil
        if !demo {
            setFocusedChat(nil)
            refreshFocusedChat(urgent: true)
        }
    }

    private func refreshFocusedChat(urgent: Bool = false) {
        guard !demo else { return }
        let foreground = NSWorkspace.shared.frontmostApplication
        if let foreground, CurrentChatFocus.host(for: foreground.bundleIdentifier) != nil {
            lastTrackedApplication = foreground
        }
        guard !hidden else { return }
        if urgent {
            activationRevision += 1
            focusRefreshPending = true
        }
        let windowNumber = foreground.flatMap { app -> CGWindowID? in
            guard CurrentChatFocus.host(for: app.bundleIdentifier) != nil else { return nil }
            return CurrentChatFocus.frontWindow(of: app)?.number
        }
        if observedWindow != windowNumber {
            observedWindow = windowNumber
            setFocusedChat(nil)
        }
        guard !focusCheckInProgress else { return }
        focusRefreshPending = false
        guard windowNumber != nil else { return }
        guard let app = foreground, !app.isTerminated,
              let host = CurrentChatFocus.host(for: app.bundleIdentifier),
              list.chats.contains(where: { $0.routes.contains { $0.host == host } }) else {
            setFocusedChat(nil)
            return
        }
        if host == .ghostty, let url = app.bundleURL, let bundle = Bundle(url: url), !Host.ghosttySupportsTTY(at: bundle) {
            setFocusedChat(nil)
            return
        }
        let revision = activationRevision
        let pid = app.processIdentifier
        let url = app.bundleURL
        focusCheckInProgress = true
        Task {
            defer {
                focusCheckInProgress = false
                if focusRefreshPending { refreshFocusedChat() }
            }
            let selected = await Task.detached(priority: .utility) { () -> Destination? in
                guard let url, let tty = await Focus.selectedTerminal(host, pid: pid, appURL: url) else { return nil }
                return .terminal(host, tty)
            }.value
            guard !hidden, revision == activationRevision,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            guard let windowNumber, CurrentChatFocus.frontWindow(of: app)?.number == windowNumber else {
                setFocusedChat(nil)
                return
            }
            setFocusedChat(selected.flatMap { Chat.focusedID(at: $0, in: list.chats) })
        }
    }

    private func setFocusedChat(_ id: String?) {
        guard list.focusedID != id else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { list.focusedID = id }
    }

    private func update(_ chats: [Chat]) {
        let sorted = list.ordered(chats)
        if list.chats != sorted {
            let animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? nil : Animation.easeInOut(duration: ChatStack.resizeDuration)
            withAnimation(animation) { list.chats = sorted }
        }
        if let focused = list.focusedID, !sorted.contains(where: { $0.id == focused }) { setFocusedChat(nil) }
        status.button?.toolTip = "Chatterbox · \(chats.count) live chats"
        layout()
    }

    @objc private func layout() {
        layoutPanel(animated: false)
    }

    private func resize(to height: CGFloat) {
        guard !list.chats.isEmpty, height > 0, contentHeight != height else { return }
        contentHeight = height
        layoutPanel(animated: true)
    }

    private func layoutPanel(animated: Bool) {
        guard !hidden, !list.chats.isEmpty, let screen = NSScreen.screens.first else {
            panel.orderOut(nil)
            targetFrame = nil
            if list.chats.isEmpty { contentHeight = nil }
            return
        }
        let area = screen.visibleFrame
        let count = CGFloat(list.chats.count)
        let estimatedHeight = count * ChatStack.minimumCardHeight + (count - 1) * ChatStack.spacing + ChatStack.inset * 2
        let height = min(contentHeight ?? estimatedHeight, max(1, area.height - 16))
        let screenFrame = screen.frame
        let width = min(ChatStack.width, screenFrame.width)
        let frame = NSRect(x: screenFrame.minX, y: area.midY - height / 2, width: width, height: height)
        if list.alwaysOnTop {
            panel.level = area.minX > screenFrame.minX ? .statusBar : .floating
        } else {
            panel.level = .normal
        }
        if frame != targetFrame {
            targetFrame = frame
            if animated && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = ChatStack.resizeDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(frame, display: true)
                }
            } else {
                panel.setFrame(frame, display: true)
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshLaunchAtLoginStatus()
        menu.removeAllItems()
        add(hidden ? "Show Chats" : "Hide Chats", #selector(toggleChats))
        let startup = add("Launch at Startup", #selector(toggleLogin))
        startup.state = list.launchAtStartup ? .on : .off
        if list.launchAtLoginStatus == .requiresApproval {
            startup.toolTip = "Awaiting approval in macOS Login Items."
        }
        add("Always on Top", #selector(toggleAlwaysOnTop)).state = list.alwaysOnTop ? .on : .off
        addFocusPermissionItem()
        if let lastError { add(lastError, nil) }
        menu.addItem(.separator())
        if list.chats.isEmpty { add("No live chats", nil) }
        for chat in list.chats {
            let item = add("\(chat.title) · \(chat.statusLine)", #selector(selectChat))
            item.representedObject = chat.id
            item.toolTip = chat.primary.destination.action
        }
        menu.addItem(.separator())
        add(versionLabel, nil)
        add("Quit Chatterbox", #selector(quit))
    }

    @discardableResult
    private func add(_ label: String, _ action: Selector?) -> NSMenuItem {
        let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func selectChat(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { focus(id) }
    }

    private func focus(_ id: String) {
        guard !demo, !focusInProgress else { return }
        focusInProgress = true
        let cached = list.chats.first { $0.id == id }
        Task {
            defer { focusInProgress = false }
            let destination: Destination
            if let cached, await Task.detached(priority: .userInitiated, operation: { Focus.isLive(cached.primary) }).value {
                destination = cached.primary.destination
            } else {
                let chats = await discovery.scan()
                update(chats)
                let chat = chats.first { $0.id == id }
                    ?? chats.first { chat in
                        cached?.routes.contains { route in chat.routes.contains { $0.identity == route.identity } } == true
                            && cached?.id.contains(":pid:") == true
                    }
                guard let chat else { lastError = "This chat is no longer open."; return }
                destination = chat.primary.destination
            }
            lastError = await Focus.perform(destination)
            if lastError == nil {
                focusPulse.show(for: destination)
                refreshFocusedChat(urgent: true)
            } else {
                scan()
            }
        }
    }

    @objc private func toggleChats() {
        hidden.toggle()
        if hidden { setFocusedChat(nil) } else { refreshFocusedChat() }
        UserDefaults.standard.set(hidden, forKey: "hideEyes")
        layout()
    }

    private func addFocusPermissionItem() {
        let candidates = [NSWorkspace.shared.frontmostApplication, lastTrackedApplication].compactMap { $0 }
        guard !demo, let app = candidates.first(where: {
            !$0.isTerminated && CurrentChatFocus.host(for: $0.bundleIdentifier) != nil
        }), let host = CurrentChatFocus.host(for: app.bundleIdentifier) else {
            add("Focus Detection — Switch to a supported terminal", nil)
            return
        }
        if host == .ghostty, let url = app.bundleURL, let bundle = Bundle(url: url),
           !Host.ghosttySupportsTTY(at: bundle) {
            add("Focus Detection — Unsupported by this Ghostty version", nil)
            return
        }
        let item = add("Focus Detection — Checking \(host.rawValue)…", nil)
        let pid = app.processIdentifier
        Task {
            let permission = await Task.detached(priority: .utility) { Focus.permission(for: pid) }.value
            switch permission {
            case .granted:
                item.title = "Focus Detection — Enabled for \(host.rawValue)"
            case .required:
                item.title = "Enable Focus Detection for \(host.rawValue)…"
                item.action = #selector(enableFocusDetection(_:))
                item.representedObject = app
            case .denied:
                item.title = "Focus Detection — Permission denied for \(host.rawValue)"
                item.toolTip = "Allow Chatterbox in System Settings › Privacy & Security › Automation."
            case .unavailable:
                item.title = "Focus Detection — Permission unavailable for \(host.rawValue)"
            }
            item.isEnabled = permission == .required
        }
    }

    @objc private func enableFocusDetection(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? NSRunningApplication, !app.isTerminated else { return }
        let pid = app.processIdentifier
        Task {
            _ = await Task.detached(priority: .utility) { Focus.permission(for: pid, askIfNeeded: true) }.value
            refreshFocusedChat(urgent: true)
        }
    }

    @objc private func toggleAlwaysOnTop() {
        setAlwaysOnTop(!list.alwaysOnTop)
    }

    private func setAlwaysOnTop(_ enabled: Bool) {
        list.alwaysOnTop = enabled
        UserDefaults.standard.set(enabled, forKey: "alwaysOnTop")
        layout()
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        if list.launchAtLoginStatus != status { list.launchAtLoginStatus = status }
    }

    private func offerLaunchAtLogin() {
        let defaults = UserDefaults.standard
        guard !demo, Bundle.main.bundleURL.pathExtension == "app",
              !defaults.bool(forKey: Self.launchAtLoginPromptKey) else { return }
        let status = SMAppService.mainApp.status
        defaults.set(true, forKey: Self.launchAtLoginPromptKey)
        guard status != .enabled, status != .requiresApproval else { return }

        let alert = NSAlert()
        alert.messageText = "Launch Chatterbox at login?"
        alert.informativeText = "You can change this setting from the menu bar or by right-clicking any chat tile."
        alert.addButton(withTitle: "Launch at Startup")
        alert.addButton(withTitle: "No Thanks").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { setLaunchAtLogin(true) }
    }

    @objc private func toggleLogin() {
        refreshLaunchAtLoginStatus()
        setLaunchAtLogin(!list.launchAtStartup)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        UserDefaults.standard.set(true, forKey: Self.launchAtLoginPromptKey)
        defer { refreshLaunchAtLoginStatus() }
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
        } catch {
            let alert = NSAlert(error: error)
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }

        if enabled && service.status == .requiresApproval {
            let alert = NSAlert()
            alert.messageText = "Approve Chatterbox in Login Items"
            alert.informativeText = "macOS needs your approval before Chatterbox can start at login."
            alert.addButton(withTitle: "Open Login Items")
            alert.addButton(withTitle: "Done")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private static var examples: [Chat] {
        let examples: [(Provider, Activity, String, Host, ToolActivity?)] = [
            (.claude, .tool, "Chatterbox", .iterm, ToolActivity(name: "Edit", path: "Interface.swift")),
            (.codex, .approval, "Backend", .terminal, ToolActivity(name: "Bash", path: nil)),
            (.claude, .waiting, "Docs", .ghostty, nil),
            (.codex, .working, "Client", .terminal, nil),
            (.claude, .ready, "Chatterbox", .iterm, nil),
            (.codex, .unknown, "Sandbox", .iterm, nil),
            (.claude, .error, "Scripts", .terminal, nil),
            (.codex, .tool, "Pipeline", .ghostty, ToolActivity(name: "Bash", path: nil))
        ]
        return examples.enumerated().map { index, example in
            let (provider, activity, project, host, tool) = example
            let identity = ProcessIdentity(pid: Int32(index), seconds: UInt64(index), microseconds: 0)
            let destination: Destination = activity == .unknown ? .unavailable : .host(host)
            let summary: String?
            switch index {
            case 0: summary = "Added focus detection and verified that switching terminal panes updates the outline."
            case 1: summary = "Updated the API tests to cover missing and expired credentials."
            case 4: summary = "Documented how to install Chatterbox and enable terminal integration."
            default: summary = nil
            }
            return Chat(id: "demo-\(index)", provider: provider,
                        routes: [ChatRoute(identity: identity, destination: destination, activity: activity,
                                           updatedAt: 0, project: project, host: host, tool: tool,
                                           lastWork: summary.flatMap { LastWork(reply: $0, completedAt: 0) })])
        }
    }
}
