import CryptoKit
import Foundation
import Observation

/// Per-chat Live Status opt-in state and pure helpers for human 1:1 `webxdc-native` `presence` v1.
@MainActor @Observable final class LivePresence {
    static let shared = LivePresence()

    private static let enabledChatsDefaultsKey = "digues.livePresence.enabledChats.v1"
    private static let lastAnchorSentDefaultsKey = "digues.livePresence.lastAnchorSent.v1"
    nonisolated static let anchorRecreateCooldown: TimeInterval = 24 * 60 * 60
    nonisolated static let idleHysteresisMs = 400

    struct AnchorCandidate: Sendable, Equatable {
        let messageId: Int
        let senderTag: String
    }

    private var enabledChats: Set<PresenceStore.ChatKey> = []
    @ObservationIgnored private var lastAnchorSentAt: [PresenceStore.ChatKey: Date] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date

    init(defaults: UserDefaults = .standard, now: @escaping @Sendable () -> Date = { .now }) {
        self.defaults = defaults
        self.now = now
        if let saved = defaults.stringArray(forKey: Self.enabledChatsDefaultsKey) {
            for raw in saved {
                if let key = Self.parseKey(raw) { enabledChats.insert(key) }
            }
        }
        if let savedDates = defaults.dictionary(forKey: Self.lastAnchorSentDefaultsKey) as? [String: Double] {
            for (raw, timestamp) in savedDates {
                if let key = Self.parseKey(raw) {
                    lastAnchorSentAt[key] = Date(timeIntervalSince1970: timestamp)
                }
            }
        }
    }

    func isEnabled(accountId: Int, chatId: Int) -> Bool {
        enabledChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
    }

    func setEnabled(_ enabled: Bool, accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        if enabled {
            guard enabledChats.insert(key).inserted else { return }
        } else {
            guard enabledChats.remove(key) != nil else { return }
        }
        persistEnabledChats()
    }

    func canSendAnchor(accountId: Int, chatId: Int) -> Bool {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        guard let last = lastAnchorSentAt[key] else { return true }
        return now().timeIntervalSince(last) >= Self.anchorRecreateCooldown
    }

    func recordAnchorSent(accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        lastAnchorSentAt[key] = now()
        persistLastAnchorSent()
    }

    func forget(accountId: Int) {
        let hadEnabled = enabledChats.contains { $0.accountId == accountId }
        if hadEnabled {
            enabledChats = enabledChats.filter { $0.accountId != accountId }
            persistEnabledChats()
        }
        let hadSent = lastAnchorSentAt.keys.contains { $0.accountId == accountId }
        if hadSent {
            lastAnchorSentAt = lastAnchorSentAt.filter { $0.key.accountId != accountId }
            persistLastAnchorSent()
        }
    }

    /// First 8 bytes of SHA-256 of the normalized email address (16 lowercase hex chars), used to filter own multi-device frames.
    nonisolated static func selfTag(address: String) -> String {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Picks the newest anchor per sender tag, then the lowest sender tag so both peers converge deterministically.
    nonisolated static func chooseAnchor(candidates: [AnchorCandidate]) -> AnchorCandidate? {
        var newestBySender: [String: AnchorCandidate] = [:]
        for candidate in candidates {
            if let existing = newestBySender[candidate.senderTag] {
                if candidate.messageId > existing.messageId {
                    newestBySender[candidate.senderTag] = candidate
                }
            } else {
                newestBySender[candidate.senderTag] = candidate
            }
        }
        return newestBySender.values.min { lhs, rhs in
            if lhs.senderTag != rhs.senderTag { return lhs.senderTag < rhs.senderTag }
            return lhs.messageId < rhs.messageId
        }
    }

    /// Encodes a human `presence` v1 JSON payload with a device-independent `from` tag.
    nonisolated static func encodePayload(kind: PresenceKind, ttlMs: Int?, from: String) -> Data? {
        guard !kind.isBotOnly, !from.isEmpty else { return nil }
        var obj: [String: Any] = [
            "v": 1,
            "t": "presence",
            "kind": kind.rawValue,
            "from": from,
        ]
        if kind != .idle, let ttlMs {
            obj["ttlMs"] = min(max(ttlMs, PresenceEvent.minTTLMs), PresenceEvent.maxTTLMs)
        }
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    nonisolated static var anchorBundleURL: URL? {
        Bundle.main.url(forResource: "live-status.presence", withExtension: "xdc")
    }

    nonisolated static func serviceText(isOutgoing: Bool, peerName: String) -> String {
        if isOutgoing {
            return String(localized: "You turned on live status")
        }
        return String(localized: "\(peerName) turned on live status")
    }

    nonisolated static var reserveLabels: [String] {
        [PresenceKind.typing, .recordingVoice, .recordingVideo, .uploading].compactMap(\.localizedFallbackLabel)
    }

    private func persistEnabledChats() {
        let keys = enabledChats.map(\.storageKey).sorted()
        defaults.set(keys, forKey: Self.enabledChatsDefaultsKey)
    }

    private func persistLastAnchorSent() {
        let dict = Dictionary(uniqueKeysWithValues: lastAnchorSentAt.map { ($0.key.storageKey, $0.value.timeIntervalSince1970) })
        defaults.set(dict, forKey: Self.lastAnchorSentDefaultsKey)
    }

    private nonisolated static func parseKey(_ raw: String) -> PresenceStore.ChatKey? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let accountId = Int(parts[0]), let chatId = Int(parts[1]) else { return nil }
        return PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
    }
}
