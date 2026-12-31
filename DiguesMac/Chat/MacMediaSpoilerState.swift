import Chatmail
import Foundation

/// Persists View Once consumption, tracks in-session Spoiler reveals, and enforces one concealment policy across Mac UI.
@MainActor final class MacMediaSpoilerState {
    static let shared = MacMediaSpoilerState()

    enum TileCover: Equatable, Sendable {
        case none
        case spoiler
        case viewOnce
        case viewed
    }

    private static let defaultsKey = "mediaSpoilerViewedOnce"
    private let defaults: UserDefaults
    private var revealedSpoilers: Set<String> = []
    private var viewedOnce: Set<String>
    private var isAuthenticating = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.viewedOnce = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    private func storageKey(accountId: Int, messageId: Int) -> String {
        "\(accountId):\(messageId)"
    }

    func isRevealed(accountId: Int, messageId: Int) -> Bool {
        revealedSpoilers.contains(storageKey(accountId: accountId, messageId: messageId))
    }

    func reveal(accountId: Int, messageId: Int) {
        revealedSpoilers.insert(storageKey(accountId: accountId, messageId: messageId))
    }

    func isViewed(accountId: Int, messageId: Int) -> Bool {
        viewedOnce.contains(storageKey(accountId: accountId, messageId: messageId))
    }

    func markViewed(accountId: Int, messageId: Int) {
        let key = storageKey(accountId: accountId, messageId: messageId)
        guard viewedOnce.insert(key).inserted else { return }
        defaults.set(Array(viewedOnce), forKey: Self.defaultsKey)
    }

    func clearAccount(accountId: Int) {
        let prefix = "\(accountId):"
        revealedSpoilers = revealedSpoilers.filter { !$0.hasPrefix(prefix) }
        let before = viewedOnce.count
        viewedOnce = viewedOnce.filter { !$0.hasPrefix(prefix) }
        if viewedOnce.count != before {
            defaults.set(Array(viewedOnce), forKey: Self.defaultsKey)
        }
    }

    /// Returns the cover state for a media tile in the chat history.
    func tileCover(for message: ChatMessage, accountId: Int, isSelfTalk: Bool) -> TileCover {
        switch message.mediaConcealment {
        case .none:
            return .none
        case .spoiler:
            return isRevealed(accountId: accountId, messageId: message.id) ? .none : .spoiler
        case .viewOnce:
            if MediaSpoiler.isLockedOutgoing(message, isSelfTalk: isSelfTalk) { return .viewOnce }
            return isViewed(accountId: accountId, messageId: message.id) ? .viewed : .viewOnce
        }
    }

    /// True when the original unblurred file may be loaded, played, dragged, or exported in normal surfaces.
    func allowsDirectMediaAccess(for message: ChatMessage, accountId: Int, isSelfTalk: Bool) -> Bool {
        tileCover(for: message, accountId: accountId, isSelfTalk: isSelfTalk) == .none
    }

    /// Drops unrevealed spoilers and all View Once items so viewer paging, filmstrip, and backfill never expose them.
    func visibleViewerMessages(from messages: [ChatMessage], accountId: Int) -> [ChatMessage] {
        messages.filter { message in
            switch message.mediaConcealment {
            case .none: true
            case .spoiler: isRevealed(accountId: accountId, messageId: message.id)
            case .viewOnce: false
            }
        }
    }

    /// Runs Touch ID / password authentication for View Once media; returns true when the View Once alert should show.
    func requestReveal(
        _ message: ChatMessage,
        accountId: Int,
        isSelfTalk: Bool,
        authenticate: @escaping @Sendable (String) async throws -> Void = DeviceOwner.confirm
    ) async -> Bool {
        guard message.isViewOnce, !MediaSpoiler.isLockedOutgoing(message, isSelfTalk: isSelfTalk) else { return false }
        guard !isAuthenticating, !isViewed(accountId: accountId, messageId: message.id) else { return false }
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            try await authenticate(String(localized: "View hidden media"))
        } catch {
            return false
        }
        guard !Task.isCancelled, !isViewed(accountId: accountId, messageId: message.id) else { return false }
        return true
    }
}
