import CryptoKit
import Foundation
import Observation

/// Per-chat Live Status opt-in state and pure helpers for human 1:1 `webxdc-native` `presence` v1.
@MainActor @Observable final class LivePresence {
    static let shared = LivePresence()

    private static let enabledChatsDefaultsKey = "digues.livePresence.enabledChats.v1"
    private static let disabledChatsDefaultsKey = "digues.livePresence.disabledChats.v1"
    private static let lastAnchorSentDefaultsKey = "digues.livePresence.lastAnchorSent.v1"
    private static let adoptCutoffDefaultsKey = "digues.livePresence.adoptCutoff.v1"
    nonisolated static let anchorRecreateCooldown: TimeInterval = 24 * 60 * 60
    nonisolated static let idleHysteresisMs = 400
    nonisolated static let onlineHeartbeatIntervalSeconds: TimeInterval = 10
    nonisolated static let onlineTTLMs = 25_000

    struct OnlineHeartbeat: Sendable, Equatable {
        let isActive: Bool
        let ttlMs: Int
        let from: String

        nonisolated static func parse(_ data: Data) -> OnlineHeartbeat? {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let vNum = root["v"] as? NSNumber, CFGetTypeID(vNum) != CFBooleanGetTypeID(),
                vNum.doubleValue == Double(vNum.intValue), vNum.intValue == 1,
                let t = root["t"] as? String, t == "online",
                let state = root["state"] as? String, state == "active" || state == "away",
                let rawFrom = root["from"] as? String,
                let from = PresenceEvent.sanitizeSingleLine(rawFrom, minLength: 1, maxLength: 64)
            else { return nil }
            let ttlMs: Int
            if let rawTTL = root["ttlMs"], !(rawTTL is NSNull) {
                guard let num = rawTTL as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
                    num.doubleValue == Double(num.intValue),
                    (1_000...30_000).contains(num.intValue)
                else { return nil }
                ttlMs = num.intValue
            } else {
                ttlMs = LivePresence.onlineTTLMs
            }
            return OnlineHeartbeat(isActive: state == "active", ttlMs: ttlMs, from: from)
        }
    }

    struct AnchorCandidate: Sendable, Equatable {
        let messageId: Int
        let senderTag: String
        let timestamp: Int64
        let rfc724Mid: String
        let isOutgoing: Bool

        init(
            messageId: Int,
            senderTag: String,
            timestamp: Int64 = 0,
            rfc724Mid: String = "",
            isOutgoing: Bool = false
        ) {
            self.messageId = messageId
            self.senderTag = senderTag
            self.timestamp = timestamp
            self.rfc724Mid = rfc724Mid
            self.isOutgoing = isOutgoing
        }
    }

    private var enabledChats: Set<PresenceStore.ChatKey> = []
    private var disabledChats: Set<PresenceStore.ChatKey> = []
    @ObservationIgnored private var lastAnchorSentAt: [PresenceStore.ChatKey: Date] = [:]
    @ObservationIgnored private var adoptCutoffTimestamp: Int64?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date

    init(defaults: UserDefaults = .standard, now: @escaping @Sendable () -> Date = { .now }) {
        self.defaults = defaults
        self.now = now
        let hadLegacyState =
            defaults.object(forKey: Self.disabledChatsDefaultsKey) == nil
            && (defaults.object(forKey: Self.enabledChatsDefaultsKey) != nil
                || defaults.object(forKey: Self.lastAnchorSentDefaultsKey) != nil)
        if let saved = defaults.stringArray(forKey: Self.enabledChatsDefaultsKey) {
            for raw in saved {
                if let key = Self.parseKey(raw) { enabledChats.insert(key) }
            }
        }
        if let savedDisabled = defaults.stringArray(forKey: Self.disabledChatsDefaultsKey) {
            for raw in savedDisabled {
                if let key = Self.parseKey(raw), !enabledChats.contains(key) { disabledChats.insert(key) }
            }
        }
        if let savedDates = defaults.dictionary(forKey: Self.lastAnchorSentDefaultsKey) as? [String: Double] {
            for (raw, timestamp) in savedDates {
                if let key = Self.parseKey(raw) {
                    lastAnchorSentAt[key] = Date(timeIntervalSince1970: timestamp)
                }
            }
        }
        if let savedCutoff = defaults.object(forKey: Self.adoptCutoffDefaultsKey) as? NSNumber {
            adoptCutoffTimestamp = savedCutoff.int64Value
        }
        if hadLegacyState {
            for key in lastAnchorSentAt.keys where !enabledChats.contains(key) {
                disabledChats.insert(key)
            }
            if adoptCutoffTimestamp == nil {
                let cutoff = Int64(now().timeIntervalSince1970)
                adoptCutoffTimestamp = cutoff
                defaults.set(cutoff, forKey: Self.adoptCutoffDefaultsKey)
            }
            persistDisabledChats()
        } else if defaults.object(forKey: Self.disabledChatsDefaultsKey) == nil {
            // Stamp fresh installs on first launch so enabling a chat never triggers legacy migration on relaunch.
            persistDisabledChats()
        }
    }

    func isEnabled(accountId: Int, chatId: Int) -> Bool {
        enabledChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
    }

    func isExplicitlyDisabled(accountId: Int, chatId: Int) -> Bool {
        disabledChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
    }

    func setEnabled(_ enabled: Bool, accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        if enabled {
            let insertedEnabled = enabledChats.insert(key).inserted
            let removedDisabled = disabledChats.remove(key) != nil
            if insertedEnabled { persistEnabledChats() }
            if removedDisabled { persistDisabledChats() }
        } else {
            let removedEnabled = enabledChats.remove(key) != nil
            let insertedDisabled = disabledChats.insert(key).inserted
            if removedEnabled { persistEnabledChats() }
            if insertedDisabled { persistDisabledChats() }
        }
    }

    /// False for pre-upgrade anchors on installs that used Live Status before explicit opt-out tracking existed.
    func canAdoptAnchor(timestamp: Int64) -> Bool {
        guard let cutoff = adoptCutoffTimestamp else { return true }
        return timestamp >= cutoff
    }

    /// Adopts Live Status on a secondary device when the chat is unset and an outgoing anchor already exists.
    @discardableResult
    func adoptIfUnset(accountId: Int, chatId: Int) -> Bool {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        guard !enabledChats.contains(key), !disabledChats.contains(key), lastAnchorSentAt[key] == nil else { return false }
        enabledChats.insert(key)
        persistEnabledChats()
        return true
    }

    func canSendAnchor(accountId: Int, chatId: Int) -> Bool {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        guard let last = lastAnchorSentAt[key] else { return true }
        return now().timeIntervalSince(last) >= Self.anchorRecreateCooldown
    }

    func anchorSentDate(accountId: Int, chatId: Int) -> Date? {
        lastAnchorSentAt[PresenceStore.ChatKey(accountId: accountId, chatId: chatId)]
    }

    func recordAnchorSent(accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        lastAnchorSentAt[key] = now()
        persistLastAnchorSent()
    }

    func restoreAnchorSent(_ date: Date?, accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        if let date {
            lastAnchorSentAt[key] = date
        } else {
            lastAnchorSentAt.removeValue(forKey: key)
        }
        persistLastAnchorSent()
    }

    func forget(accountId: Int) {
        let hadEnabled = enabledChats.contains { $0.accountId == accountId }
        if hadEnabled {
            enabledChats = enabledChats.filter { $0.accountId != accountId }
            persistEnabledChats()
        }
        let hadDisabled = disabledChats.contains { $0.accountId == accountId }
        if hadDisabled {
            disabledChats = disabledChats.filter { $0.accountId != accountId }
            persistDisabledChats()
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

    /// Picks the newest anchor per sender by shared `(timestamp, rfc724Mid)`, then the lowest sender tag so all devices converge.
    nonisolated static func chooseAnchor(candidates: [AnchorCandidate]) -> AnchorCandidate? {
        var newestBySender: [String: AnchorCandidate] = [:]
        for candidate in candidates {
            if let existing = newestBySender[candidate.senderTag] {
                if isNewer(candidate, than: existing) {
                    newestBySender[candidate.senderTag] = candidate
                }
            } else {
                newestBySender[candidate.senderTag] = candidate
            }
        }
        return newestBySender.values.min { lhs, rhs in
            if lhs.senderTag != rhs.senderTag { return lhs.senderTag < rhs.senderTag }
            return isNewer(rhs, than: lhs)
        }
    }

    private nonisolated static func isNewer(_ lhs: AnchorCandidate, than rhs: AnchorCandidate) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
        if lhs.rfc724Mid != rhs.rfc724Mid { return lhs.rfc724Mid > rhs.rfc724Mid }
        return lhs.messageId > rhs.messageId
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

    /// Encodes a human in-chat `online` heartbeat (`active` or `away`) with a device-independent `from` tag.
    nonisolated static func encodeOnlinePayload(isActive: Bool, ttlMs: Int = onlineTTLMs, from: String) -> Data? {
        guard !from.isEmpty else { return nil }
        var obj: [String: Any] = [
            "v": 1,
            "t": "online",
            "state": isActive ? "active" : "away",
            "from": from,
        ]
        if isActive {
            obj["ttlMs"] = min(max(ttlMs, 1_000), 30_000)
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

    nonisolated static var onlineLabel: String {
        String(localized: "online")
    }

    nonisolated static var reserveLabels: [String] {
        [onlineLabel]
            + [
                PresenceKind.typing, .recordingVoice, .recordingVideo,
                .choosingSticker, .choosingGif,
                .uploading, .uploadingPhoto, .uploadingVideo, .uploadingFile,
            ].compactMap(\.localizedFallbackLabel)
    }

    private func persistEnabledChats() {
        let keys = enabledChats.map(\.storageKey).sorted()
        defaults.set(keys, forKey: Self.enabledChatsDefaultsKey)
    }

    private func persistDisabledChats() {
        let keys = disabledChats.map(\.storageKey).sorted()
        defaults.set(keys, forKey: Self.disabledChatsDefaultsKey)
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
