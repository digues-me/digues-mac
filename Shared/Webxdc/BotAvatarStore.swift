import Foundation
import Observation

/// Tracks the highest-revision validated `bot-avatar` v1 archive per `(accountId, chatId)`.
@MainActor @Observable final class BotAvatarStore {
    static let shared = BotAvatarStore()

    private static let maxCachedAvatars = 8
    private static let maxTotalDecodedBytes = 32 * 1024 * 1024

    private var avatars: [PresenceStore.ChatKey: BotAvatar] = [:]
    @ObservationIgnored private var messageIdByChat: [PresenceStore.ChatKey: Int] = [:]
    @ObservationIgnored private var accessOrder: [PresenceStore.ChatKey] = []
    @ObservationIgnored private var inspectedMessages: Set<WebxdcStore.Key> = []
    @ObservationIgnored private var inFlight: [WebxdcStore.Key: Task<BotAvatar?, Never>] = [:]
    @ObservationIgnored private var accountGenerations: [Int: Int] = [:]

    private init() {}

    func avatar(accountId: Int, chatId: Int) -> BotAvatar? {
        avatars[PresenceStore.ChatKey(accountId: accountId, chatId: chatId)]
    }

    func forget(accountId: Int) {
        accountGenerations[accountId, default: 0] += 1
        avatars = avatars.filter { $0.key.accountId != accountId }
        messageIdByChat = messageIdByChat.filter { $0.key.accountId != accountId }
        accessOrder.removeAll { $0.accountId == accountId }
        inspectedMessages = inspectedMessages.filter { $0.accountId != accountId }
        for (key, task) in inFlight where key.accountId == accountId { task.cancel() }
        inFlight = inFlight.filter { $0.key.accountId != accountId }
    }

    private func evictIfNeeded(keeping protectedKey: PresenceStore.ChatKey) {
        var totalBytes = avatars.values.reduce(0) { $0 + $1.estimatedDecodedBytes }
        while avatars.count > Self.maxCachedAvatars || totalBytes > Self.maxTotalDecodedBytes,
            let oldest = accessOrder.first(where: { $0 != protectedKey })
        {
            accessOrder.removeAll { $0 == oldest }
            if let removed = avatars.removeValue(forKey: oldest) {
                totalBytes -= removed.estimatedDecodedBytes
            }
            if let oldMsgId = messageIdByChat.removeValue(forKey: oldest) {
                inspectedMessages.remove(WebxdcStore.Key(accountId: oldest.accountId, messageId: oldMsgId))
            }
        }
    }

    /// Validates and ingests an `.avatar.xdc` message if it passes trust rules and has a higher `rev`.
    func ingest(
        accountId: Int,
        chatId: Int,
        messageId: Int,
        file: String?,
        isOutgoing: Bool,
        isOneToOne: Bool,
        isPeerBot: Bool
    ) async {
        let trust = WebxdcNativeTrust.Context(
            isOutgoing: isOutgoing, isOneToOneChat: isOneToOne, isPeerBot: isPeerBot)
        guard WebxdcNativeTrust.allows(.botAvatarV1, in: trust), let file else { return }

        let msgKey = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard !inspectedMessages.contains(msgKey) else { return }

        let startedAccountGen = accountGenerations[accountId] ?? 0
        let task: Task<BotAvatar?, Never>
        if let existing = inFlight[msgKey] {
            task = existing
        } else {
            let keyPrefix = "bot-avatar:\(accountId):\(chatId):\(messageId)"
            let created = Task {
                await BotAvatarLoader.load(file: file, keyPrefix: keyPrefix)
            }
            inFlight[msgKey] = created
            task = created
        }

        let loaded = await task.value
        if inFlight[msgKey] == task {
            inFlight.removeValue(forKey: msgKey)
        }
        guard !Task.isCancelled, (accountGenerations[accountId] ?? 0) == startedAccountGen else { return }
        guard let loaded else {
            if FileManager.default.fileExists(atPath: file) {
                inspectedMessages.insert(msgKey)
            }
            return
        }

        inspectedMessages.insert(msgKey)
        let chatKey = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        if let existing = avatars[chatKey], loaded.rev <= existing.rev {
            return
        }
        avatars[chatKey] = loaded
        messageIdByChat[chatKey] = messageId
        accessOrder.removeAll { $0 == chatKey }
        accessOrder.append(chatKey)
        evictIfNeeded(keeping: chatKey)
        PresenceStore.shared.markNativeSupported(accountId: accountId, chatId: chatId)
    }
}
