import Chatmail
import Foundation

extension PastedLinkCleaner {
    /// Received text with tracking removed, or nil when nothing changes. Only the display changes; core keeps the original.
    @MainActor static func cleanedReceived(_ message: ChatMessage, enabled: Bool) -> String? {
        message.isOutgoing || message.isInfo ? nil : cleanedShown(message.text, enabled: enabled)
    }

    /// Received text for display (quotes, previews) without tracking, or nil when nothing changes. Code stays as sent.
    @MainActor static func cleanedShown(_ text: String, enabled: Bool) -> String? {
        guard enabled, text.contains("://"), text.contains("?") || text.contains("/ref=") else { return nil }
        // A row reads this many times per pass; a new filter list empties the cache.
        let key = text
        if let cached = receivedCache[key] { return cached }
        let cleaned = clean(text, filter: TrackingFilterStore.shared.filter, skipping: codeRanges(text))
        let result = cleaned == text ? nil : cleaned
        if receivedCache.count > 500 { receivedCache.removeAll() }
        receivedCache.updateValue(result, forKey: key)
        return result
    }

    /// Cleans outgoing text (captions, notification replies) when the "Pasted Links" setting is on.
    @MainActor static func cleanOutgoing(_ text: String) -> String {
        guard UserDefaults.standard.bool(forKey: preferenceKey) else { return text }
        return clean(text, filter: TrackingFilterStore.shared.filter, skipping: codeRanges(text))
    }

    /// Mirrors the toggle into the app group so the share extension reads the same preference.
    @MainActor static func mirrorPreferenceToAppGroup() {
        #if os(iOS)
            AppGroup.defaults?.set(UserDefaults.standard.bool(forKey: preferenceKey), forKey: preferenceKey)
        #endif
    }

    @MainActor private static var receivedCache: [String: String?] = [:]

    /// A refreshed list may clean differently, even at the same address.
    @MainActor static func forgetReceived() { receivedCache.removeAll() }
}
