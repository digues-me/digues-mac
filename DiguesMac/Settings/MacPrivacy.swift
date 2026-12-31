import AppKit

@MainActor
enum MacPrivacyCover {
    static let key = "hidesInAppSwitcher"
    private static var covers: [NSView] = []
    /// `"accountId:chatId"` keys for locked chats currently open in the main window.
    private static var openLockedChats: Set<String> = []

    static var hasOpenLockedChat: Bool { !openLockedChats.isEmpty }

    static func markLockedChatOpen(accountId: Int, chatId: Int) {
        openLockedChats.insert(ChatLockPreferences.chatKey(accountId: accountId, chatId: chatId))
    }

    static func unmarkLockedChat(accountId: Int, chatId: Int) {
        openLockedChats.remove(ChatLockPreferences.chatKey(accountId: accountId, chatId: chatId))
    }

    static func clearOpenLockedChats() {
        openLockedChats.removeAll()
    }

    private static var shouldCover: Bool {
        UserDefaults.standard.bool(forKey: key) || (hasOpenLockedChat && !DeviceOwner.isAuthenticating)
    }

    static func show() {
        guard shouldCover, covers.isEmpty else { return }
        for window in NSApp.windows where window.isVisible { cover(window) }
    }

    /// Covers a window that opens while the app is in the background, before it is ordered in.
    static func coverIfInactive(_ window: NSWindow) {
        guard shouldCover, !NSApp.isActive else { return }
        cover(window)
    }

    private static func cover(_ window: NSWindow) {
        guard let content = window.contentView, !covers.contains(where: { $0.superview === content }) else { return }
        let cover = NSVisualEffectView(frame: content.bounds)
        cover.material = .hudWindow
        cover.state = .active
        cover.blendingMode = .withinWindow
        cover.autoresizingMask = [.width, .height]
        content.addSubview(cover)
        covers.append(cover)
    }

    static func hide() {
        for cover in covers { cover.removeFromSuperview() }
        covers.removeAll()
    }
}
