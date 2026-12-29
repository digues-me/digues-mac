import AppKit

@MainActor
final class MacChatAppearance: NSObject {
    static let shared = MacChatAppearance()
    static let fontKey = "macMessageFontSize"
    static let cornerKey = "messageCornerRadius"
    static var fontSize: CGFloat { min(28, max(10, (UserDefaults.standard.object(forKey: fontKey) as? CGFloat) ?? 13)) }
    static var cornerRadius: CGFloat { min(16, max(8, (UserDefaults.standard.object(forKey: cornerKey) as? CGFloat) ?? 16)) }
    private var loop: ObservationLoop?

    func start() {
        guard loop == nil else { return }
        loop = ObservationLoop { [weak self] in self?.update() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    /// System notifications can arrive on any thread.
    @objc nonisolated private func systemChanged() { Task { @MainActor [weak self] in self?.update() } }

    @objc private func update() {
        let store = AppearanceStore.shared
        let name: NSAppearance.Name? =
            switch store.settings.mode {
            case .system: nil
            case .light: .aqua
            case .dark: .darkAqua
            }
        if NSApp.appearance?.name != name { NSApp.appearance = name.flatMap(NSAppearance.init(named:)) }
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let background: NSColor =
            store.macPalette(isDark: dark) == nil
            ? NSColor(store.theme(isDark: dark).list.blocksBackground) : .windowBackgroundColor
        for window in NSApp.windows where window is DiguesWindow && window.backgroundColor != background {
            window.backgroundColor = background
        }
    }
}
