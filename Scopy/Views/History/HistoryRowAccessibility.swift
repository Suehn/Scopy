import AppKit
import ScopyKit

/// Which accessibility annotations history rows carry. Drawn and mounted rows share this rule.
enum HistoryRowAccessibility {
    case hidden
    case standard
    /// Adds the item identifier and selection value that UI automation addresses rows by.
    case automation

    static let current: HistoryRowAccessibility = {
        let environment = ProcessInfo.processInfo.environment
        if environment["SCOPY_SCROLL_PROFILE"] == "1" {
            return environment["SCOPY_PROFILE_ACCESSIBILITY"] == "1" ? .automation : .hidden
        }
        return ProcessInfo.processInfo.arguments.contains("--uitesting") ? .automation : .standard
    }()

    /// Joins label parts with the separator SwiftUI uses for combined children, which is
    /// localized (", " in English, "、" in Chinese).
    static func label(_ parts: [String]) -> String { parts.joined(separator: separator) }

    private static let separator = Bundle(identifier: "com.apple.SwiftUI")?
        .localizedString(forKey: "comma", value: ", ", table: nil) ?? ", "

    static func itemIdentifier(_ id: UUID) -> String { "History.Item.\(id.uuidString)" }
}

/// Stands in for the combined SwiftUI button of a drawn row, with the same role, label,
/// hint, identifier, frame and actions. The cell keeps its values current.
final class HistoryRowAccessibilityButton: NSAccessibilityElement {
    typealias Action = @MainActor @Sendable () -> Bool

    private let press: Action
    private let showMenu: Action

    init(parent: NSView, press: @escaping Action, showMenu: @escaping Action) {
        self.press = press
        self.showMenu = showMenu
        super.init()
        setAccessibilityParent(parent)
        setAccessibilityRole(.button)
        setAccessibilityHelp(String(localized: "Activate this history item"))
        setAccessibilityEnabled(true)
    }

    /// SwiftUI reports the selected attribute only on a selected row.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(isAccessibilitySelected) { return isAccessibilitySelected() }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityPerformPress() -> Bool {
        let action = press
        return MainActor.assumeIsolated { action() }
    }

    override func accessibilityPerformShowMenu() -> Bool {
        let action = showMenu
        return MainActor.assumeIsolated { action() }
    }
}
