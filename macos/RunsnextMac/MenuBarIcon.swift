import AppKit
import RunsnextClient

/// How loudly the menu bar icon reports build state. Chosen in Settings → This Mac.
/// Every style is static: the icon stays visible while the app is closed, and the closed
/// app runs no timers or animations.
enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    case minimal
    case status
    case counts

    static let preferenceKey = "menuBarIconStyle"
    static let defaultStyle = MenuBarIconStyle.status

    var id: Self { self }

    var title: String {
        switch self {
        case .minimal: "Minimal"
        case .status: "Status"
        case .counts: "Status and counts"
        }
    }

    var detail: String {
        switch self {
        case .minimal: "Changes only when a run needs you. Hover over the icon to see which."
        case .status: "A symbol for running, failed and waiting for approval."
        case .counts: "Adds counts beside the symbol, such as “1 failed · 2 running”. Takes more menu bar space."
        }
    }

    static func saved(in defaults: UserDefaults) -> MenuBarIconStyle {
        defaults.string(forKey: preferenceKey).flatMap(MenuBarIconStyle.init(rawValue:)) ?? defaultStyle
    }
}

/// What the menu bar icon reports, counted from the latest workspace.
struct MenuBarStatus: Equatable {
    var approvals = 0
    var failures = 0
    var running = 0

    init(approvals: Int = 0, failures: Int = 0, running: Int = 0) {
        self.approvals = approvals
        self.failures = failures
        self.running = running
    }

    init(_ presentation: WorkspacePresentation) {
        approvals = presentation.attentionRuns.filter { $0.normalizedStatus.isPending }.count
        failures = presentation.attentionRuns.filter { $0.normalizedStatus.isFailure }.count
        running = presentation.repoCards.flatMap(\.branches).flatMap(\.allBuilds).filter { $0.normalizedStatus.isRunning }.count
    }

    /// What VoiceOver and the tooltip say, in every style.
    var spokenSummary: String {
        var parts: [String] = []
        if approvals > 0 { parts.append(approvals == 1 ? "1 approval waiting" : "\(approvals) approvals waiting") }
        if failures > 0 { parts.append("\(failures) failed") }
        if running > 0 { parts.append("\(running) running") }
        return parts.isEmpty ? "runsnext" : "runsnext — " + parts.joined(separator: ", ")
    }
}

@MainActor
enum MenuBarIconRenderer {
    static func apply(_ style: MenuBarIconStyle, status: MenuBarStatus, to item: NSStatusItem) {
        guard let button = item.button else { return }
        let title = title(style, status)
        button.image = image(style, status)
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        item.length = title.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
        button.toolTip = status.spokenSummary
        button.setAccessibilityLabel(status.spokenSummary)
    }

    /// The text beside the symbol: every state with runs in it, what needs you first.
    /// An old failure must not hide the runs in progress.
    static func title(_ style: MenuBarIconStyle, _ status: MenuBarStatus) -> String {
        guard style == .counts else { return "" }
        var parts: [String] = []
        if status.approvals > 0 { parts.append(status.approvals == 1 ? "1 approval" : "\(status.approvals) approvals") }
        if status.failures > 0 { parts.append("\(status.failures) failed") }
        if status.running > 0 { parts.append("\(status.running) running") }
        return parts.joined(separator: " · ")
    }

    private static func image(_ style: MenuBarIconStyle, _ status: MenuBarStatus) -> NSImage? {
        switch style {
        case .minimal:
            let needsYou = status.approvals + status.failures > 0
            return template(needsYou ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
        case .status, .counts:
            if status.approvals > 0 { return colored("pause.circle.fill", .systemOrange) }
            if status.failures > 0 { return colored("xmark.circle.fill", .systemRed) }
            if status.running > 0 { return template("arrow.triangle.2.circlepath") }
            return template("bolt.horizontal.circle")
        }
    }

    private static let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)

    private static func template(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }

    /// A solid colored disc with a white mark, so the state reads on any wallpaper tint.
    private static func colored(_ name: String, _ color: NSColor) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration.applying(NSImage.SymbolConfiguration(paletteColors: [.white, color])))
        image?.isTemplate = false
        return image
    }
}
