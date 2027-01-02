import Chatmail
import Foundation
import Observation

/// Tracks the highest-revision validated `bot-avatar` v1 archive per `(accountId, chatId)`,
/// plus a per-profile on-disk cache (`Caches/bot-avatars/<accountId>/`) for zero-flicker chat list posters and idle playback.
@MainActor @Observable final class BotAvatarStore {
    struct CachedChatListAvatar: Sendable, Equatable {
        let rev: Int
        let presentation: BotAvatarManifest.Presentation
        let posterURL: URL
        let idleVideoURL: URL?
        let idleWebPURL: URL?

        init(
            rev: Int,
            presentation: BotAvatarManifest.Presentation,
            posterURL: URL,
            idleVideoURL: URL?,
            idleWebPURL: URL? = nil
        ) {
            self.rev = rev
            self.presentation = presentation
            self.posterURL = posterURL
            self.idleVideoURL = idleVideoURL
            self.idleWebPURL = idleWebPURL
        }
    }

    static let shared = BotAvatarStore()

    private static let maxCachedAvatars = 8
    private static let maxTotalDecodedBytes = 32 * 1024 * 1024

    private let cacheRoot: URL
    private(set) var revision = 0
    private var avatars: [PresenceStore.ChatKey: BotAvatar] = [:]
    private var persistedByChat: [PresenceStore.ChatKey: CachedChatListAvatar] = [:]
    @ObservationIgnored private var hydratedAccounts: Set<Int> = []
    @ObservationIgnored private var messageIdByChat: [PresenceStore.ChatKey: Int] = [:]
    @ObservationIgnored private var accessOrder: [PresenceStore.ChatKey] = []
    @ObservationIgnored private var inspectedMessages: Set<WebxdcStore.Key> = []
    @ObservationIgnored private var inFlight: [WebxdcStore.Key: Task<BotAvatar?, Never>] = [:]
    @ObservationIgnored private var chatIngestTail: [PresenceStore.ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var accountGenerations: [Int: Int] = [:]
    @ObservationIgnored private var scannedChats: Set<PresenceStore.ChatKey> = []

    init(cacheRoot: URL? = nil) {
        if let cacheRoot {
            self.cacheRoot = cacheRoot
        } else {
            let base =
                FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheRoot = base.appendingPathComponent("bot-avatars", isDirectory: true)
        }
    }

    func avatar(accountId: Int, chatId: Int) -> BotAvatar? {
        guard !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chatId) else { return nil }
        return avatars[PresenceStore.ChatKey(accountId: accountId, chatId: chatId)]
    }

    /// Synchronous read-only frame-0 lookup for chat list rows (never mutates `@Observable` state during view updates).
    func chatListAvatar(accountId: Int, chatId: Int) -> CachedChatListAvatar? {
        guard !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chatId) else { return nil }
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        if let live = avatars[key], let posterURL = live.posterURL {
            return CachedChatListAvatar(
                rev: live.rev,
                presentation: live.presentation,
                posterURL: posterURL,
                idleVideoURL: live.idleVideoURL,
                idleWebPURL: live.idleWebPURL
            )
        }
        guard let cached = persistedByChat[key],
            FileManager.default.fileExists(atPath: cached.posterURL.path)
        else { return nil }
        return cached
    }

    /// Reads `Caches/bot-avatars/<accountId>/` synchronously on startup so the first chat-list frame has transparent posters.
    func hydrateFromDisk(accountId: Int) {
        guard !hydratedAccounts.contains(accountId) else { return }
        hydratedAccounts.insert(accountId)
        let accountDir = cacheRoot.appendingPathComponent("\(accountId)", isDirectory: true)
        let fm = FileManager.default
        guard
            let folders = try? fm.contentsOfDirectory(
                at: accountDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }

        var hydratedAny = false
        for folder in folders {
            // Folder format: <chatId>-<messageId>-rev<rev>
            let parts = folder.lastPathComponent.split(separator: "-")
            guard parts.count >= 3, let chatId = Int(parts[0]), let folderMsgId = Int(parts[1]) else { continue }
            let posterURL = folder.appendingPathComponent("poster.png")
            let metaURL = folder.appendingPathComponent("meta.json")
            guard fm.fileExists(atPath: posterURL.path),
                let metaData = try? Data(contentsOf: metaURL),
                let meta = try? JSONDecoder().decode(PersistedBotAvatarMeta.self, from: metaData)
            else { continue }

            var idleURL: URL? = nil
            if let idleFile = meta.idleVideoFile {
                let candidate = folder.appendingPathComponent(idleFile)
                if fm.fileExists(atPath: candidate.path) {
                    idleURL = candidate
                }
            }
            var idleWebPURL: URL? = nil
            if let idleWebPFile = meta.idleWebPFile {
                let candidate = folder.appendingPathComponent(idleWebPFile)
                if fm.fileExists(atPath: candidate.path) {
                    idleWebPURL = candidate
                }
            }

            let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            let existingMsgId = messageIdByChat[key] ?? 0
            if let existing = persistedByChat[key] {
                if folderMsgId < existingMsgId || (folderMsgId == existingMsgId && meta.rev <= existing.rev) {
                    continue
                }
            }
            messageIdByChat[key] = folderMsgId
            persistedByChat[key] = CachedChatListAvatar(
                rev: meta.rev,
                presentation: meta.presentation,
                posterURL: posterURL,
                idleVideoURL: idleURL,
                idleWebPURL: idleWebPURL
            )
            hydratedAny = true
        }
        if hydratedAny {
            BotProfileIndex.shared.markHasBots(accountId: accountId)
            revision &+= 1
        }
    }

    func forget(accountId: Int) {
        accountGenerations[accountId, default: 0] += 1
        avatars = avatars.filter { $0.key.accountId != accountId }
        persistedByChat = persistedByChat.filter { $0.key.accountId != accountId }
        hydratedAccounts.remove(accountId)
        scannedChats = scannedChats.filter { $0.accountId != accountId }
        messageIdByChat = messageIdByChat.filter { $0.key.accountId != accountId }
        accessOrder.removeAll { $0.accountId == accountId }
        inspectedMessages = inspectedMessages.filter { $0.accountId != accountId }
        for (key, task) in inFlight where key.accountId == accountId { task.cancel() }
        inFlight = inFlight.filter { $0.key.accountId != accountId }
        for (key, task) in chatIngestTail where key.accountId == accountId { task.cancel() }
        chatIngestTail = chatIngestTail.filter { $0.key.accountId != accountId }
        revision &+= 1
        let accountDir = cacheRoot.appendingPathComponent("\(accountId)", isDirectory: true)
        try? FileManager.default.removeItem(at: accountDir)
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
            if let oldMsgId = messageIdByChat[oldest] {
                inspectedMessages.remove(WebxdcStore.Key(accountId: oldest.accountId, messageId: oldMsgId))
            }
        }
    }

    private func cacheDirectory(accountId: Int, chatId: Int, messageId: Int, rev: Int) -> URL {
        cacheRoot
            .appendingPathComponent("\(accountId)", isDirectory: true)
            .appendingPathComponent("\(chatId)-\(messageId)-rev\(rev)", isDirectory: true)
    }

    private func pruneOlderCachedFolders(
        accountId: Int, chatId: Int, keepingFolderName: String, installedMessageId: Int, installedRev: Int
    ) {
        let accountDir = cacheRoot.appendingPathComponent("\(accountId)", isDirectory: true)
        let prefix = "\(chatId)-"
        guard
            let folders = try? FileManager.default.contentsOfDirectory(
                at: accountDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.hasPrefix(prefix), name != keepingFolderName, !name.hasSuffix("-rev0") else { continue }
            let parts = name.split(separator: "-")
            let folderMsgId = parts.count >= 3 ? (Int(parts[1]) ?? 0) : 0
            if folderMsgId > installedMessageId {
                continue
            }
            if folderMsgId == installedMessageId,
                let revRange = name.range(of: "-rev", options: .backwards),
                let folderRev = Int(name[revRange.upperBound...]),
                folderRev > installedRev
            {
                continue
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func shouldIngest(accountId: Int, chatId: Int, messageId: Int) -> Bool {
        let msgKey = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard !inspectedMessages.contains(msgKey) else { return false }
        let chatKey = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        let knownMsgId = messageIdByChat[chatKey] ?? 0
        if knownMsgId > 0, messageId < knownMsgId {
            return false
        }
        return true
    }

    /// Validates and ingests an `.avatar.xdc` message if it passes trust rules and is newer than the active avatar.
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

        let chatKey = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        let previous = chatIngestTail[chatKey]
        let serialized = Task { @MainActor in
            await previous?.value
            await self.ingestSerialized(
                accountId: accountId,
                chatId: chatId,
                messageId: messageId,
                file: file
            )
        }
        chatIngestTail[chatKey] = serialized
        await serialized.value
        if chatIngestTail[chatKey] == serialized {
            chatIngestTail.removeValue(forKey: chatKey)
        }
    }

    private func ingestSerialized(
        accountId: Int,
        chatId: Int,
        messageId: Int,
        file: String
    ) async {
        let msgKey = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard !inspectedMessages.contains(msgKey) else { return }
        let chatKey = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        let preKnownMsgId = messageIdByChat[chatKey] ?? 0
        if preKnownMsgId > 0, messageId < preKnownMsgId {
            inspectedMessages.insert(msgKey)
            return
        }

        let startedAccountGen = accountGenerations[accountId] ?? 0
        let task: Task<BotAvatar?, Never>
        if let existing = inFlight[msgKey] {
            task = existing
        } else {
            let keyPrefix = "bot-avatar:\(accountId):\(chatId):\(messageId)"
            let stagingTarget =
                cacheRoot
                .appendingPathComponent("\(accountId)", isDirectory: true)
                .appendingPathComponent("\(chatId)-\(messageId)-rev0", isDirectory: true)
            let created = Task {
                await BotAvatarLoader.load(file: file, keyPrefix: keyPrefix, cacheDirectory: stagingTarget)
            }
            inFlight[msgKey] = created
            task = created
        }

        let loaded = await task.value
        if inFlight[msgKey] == task {
            inFlight.removeValue(forKey: msgKey)
        }
        guard !Task.isCancelled, (accountGenerations[accountId] ?? 0) == startedAccountGen else {
            if let orphanedDir = loaded?.posterURL?.deletingLastPathComponent() {
                try? FileManager.default.removeItem(at: orphanedDir)
            }
            return
        }
        guard let loaded else {
            if FileManager.default.fileExists(atPath: file) {
                inspectedMessages.insert(msgKey)
            }
            return
        }

        inspectedMessages.insert(msgKey)
        let knownRev = max(avatars[chatKey]?.rev ?? 0, persistedByChat[chatKey]?.rev ?? 0)
        let knownMsgId = messageIdByChat[chatKey] ?? 0
        if knownMsgId > 0, messageId < knownMsgId {
            if let oldPosterURL = loaded.posterURL {
                try? FileManager.default.removeItem(at: oldPosterURL.deletingLastPathComponent())
            }
            return
        }
        if (knownMsgId == 0 || messageId == knownMsgId)
            && (loaded.rev < knownRev || (avatars[chatKey] != nil && loaded.rev <= knownRev))
        {
            if let oldPosterURL = loaded.posterURL {
                try? FileManager.default.removeItem(at: oldPosterURL.deletingLastPathComponent())
            }
            return
        }

        // Rename cache folder to include actual `rev` and prune older revisions for this chat.
        // If the exact `<chat>-<msg>-rev<rev>` folder already exists on disk (e.g. after relaunch while playing),
        // reuse it in place instead of deleting files out from under an active AVPlayer.
        var finalAvatar = loaded
        if let oldPosterURL = loaded.posterURL {
            let oldDir = oldPosterURL.deletingLastPathComponent()
            let finalDir = cacheDirectory(accountId: accountId, chatId: chatId, messageId: messageId, rev: loaded.rev)
            let fm = FileManager.default
            let alreadyInstalled =
                fm.fileExists(atPath: finalDir.appendingPathComponent("poster.png").path)
                && (loaded.idleWebPURL == nil
                    || fm.fileExists(atPath: finalDir.appendingPathComponent("idle.webp").path))
            if oldDir != finalDir {
                if alreadyInstalled {
                    try? fm.removeItem(at: oldDir)
                } else {
                    try? fm.removeItem(at: finalDir)
                    _ = try? fm.moveItem(at: oldDir, to: finalDir)
                }
                if fm.fileExists(atPath: finalDir.appendingPathComponent("poster.png").path) {
                    var remappedStates: [PresenceKind: BotAvatar.StateClip] = [:]
                    for (kind, clip) in loaded.states {
                        if case .video(let url) = clip.media {
                            let newURL = finalDir.appendingPathComponent(url.lastPathComponent)
                            remappedStates[kind] = BotAvatar.StateClip(
                                media: .video(newURL), loop: clip.loop, cacheKey: clip.cacheKey)
                        } else {
                            remappedStates[kind] = clip
                        }
                    }
                    let remappedWebP = loaded.idleWebPURL.map {
                        finalDir.appendingPathComponent($0.lastPathComponent)
                    }
                    finalAvatar = BotAvatar(
                        rev: loaded.rev,
                        presentation: loaded.presentation,
                        posterImage: loaded.posterImage,
                        posterURL: finalDir.appendingPathComponent("poster.png"),
                        idleWebPURL: remappedWebP.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil },
                        states: remappedStates,
                        estimatedDecodedBytes: loaded.estimatedDecodedBytes
                    )
                } else if !fm.fileExists(atPath: oldPosterURL.path) {
                    return
                }
            }
            if let keptPoster = finalAvatar.posterURL, fm.fileExists(atPath: keptPoster.path) {
                let keptDirName = keptPoster.deletingLastPathComponent().lastPathComponent
                pruneOlderCachedFolders(
                    accountId: accountId, chatId: chatId, keepingFolderName: keptDirName,
                    installedMessageId: messageId, installedRev: finalAvatar.rev)
                persistedByChat[chatKey] = CachedChatListAvatar(
                    rev: finalAvatar.rev,
                    presentation: finalAvatar.presentation,
                    posterURL: keptPoster,
                    idleVideoURL: finalAvatar.idleVideoURL,
                    idleWebPURL: finalAvatar.idleWebPURL
                )
            }
        }

        avatars[chatKey] = finalAvatar
        messageIdByChat[chatKey] = messageId
        accessOrder.removeAll { $0 == chatKey }
        accessOrder.append(chatKey)
        evictIfNeeded(keeping: chatKey)
        revision &+= 1
        BotProfileIndex.shared.markBotChat(accountId: accountId, chatId: chatId)
        PresenceStore.shared.markNativeSupported(accountId: accountId, chatId: chatId)
    }

    /// Bounded background scan of already-downloaded `.avatar.xdc` packs in unopened 1:1 bot chats
    /// whose peer has already been verified as a bot via batched contact lookup.
    func scanDownloadedBotAvatars(accountId: Int, knownBotChatIds: [Int], client: any CoreClient) async {
        if !hydratedAccounts.contains(accountId) {
            hydrateFromDisk(accountId: accountId)
        }
        let startedGen = accountGenerations[accountId] ?? 0
        let pending = knownBotChatIds.filter { chatId in
            let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            let needsIdleUpgrade = persistedByChat[key].map { $0.idleVideoURL == nil && $0.idleWebPURL == nil } ?? true
            return !scannedChats.contains(key) && avatars[key] == nil && needsIdleUpgrade
        }
        guard !pending.isEmpty else { return }

        for chatId in pending.prefix(12) {
            guard !Task.isCancelled, (accountGenerations[accountId] ?? 0) == startedGen else { return }
            let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            scannedChats.insert(key)

            guard let chat = try? await client.getBasicChatInfo(accountId: accountId, chatId: chatId),
                !chat.isSelfTalk, !chat.isDeviceChat, !chat.isContactRequest,
                let contactIds = try? await client.request("get_chat_contacts", [accountId, chatId], as: [Int].self)
            else { continue }
            let distinct = Set(contactIds)
            let isGroup = chat.chatType == "Group"
            if isGroup, distinct.count > 2 || (distinct.count == 2 && !distinct.contains(1)),
                BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: chatId)
            {
                BotProfileIndex.shared.revokeSubbotChat(accountId: accountId, chatId: chatId)
                continue
            }
            let eligibleMembership: Bool =
                if isGroup {
                    distinct.count == 2 && distinct.contains(1)
                        && !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chatId)
                } else {
                    chat.chatType == "Single"
                        && (distinct.count == 1 || (distinct.count == 2 && distinct.contains(1)))
                }
            guard eligibleMembership,
                let botContactId = distinct.first(where: { $0 != 1 }),
                let botPeer = try? await client.peerContact(accountId: accountId, contactId: botContactId)
            else { continue }
            guard botPeer.isBot else {
                if isGroup, BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: chatId) {
                    BotProfileIndex.shared.revokeSubbotChat(accountId: accountId, chatId: chatId)
                }
                continue
            }

            guard
                let webxdcIds = try? await client.request(
                    "get_chat_media", [accountId, chatId, "Webxdc", nil as String?, nil as String?], as: [Int].self),
                !webxdcIds.isEmpty
            else { continue }

            let recentIds = Array(webxdcIds.suffix(12))
            guard let byId = try? await client.getMessages(accountId: accountId, messageIds: recentIds) else {
                continue
            }
            for id in recentIds.reversed() {
                guard case .message(let msg) = byId[id],
                    !msg.isOutgoing,
                    msg.sender.id == botContactId,
                    msg.viewType == "Webxdc",
                    (msg.downloadState ?? "Done") == "Done",
                    let file = msg.file,
                    msg.fileName?.lowercased().hasSuffix(".avatar.xdc") == true,
                    FileManager.default.fileExists(atPath: file)
                else { continue }
                await ingest(
                    accountId: accountId,
                    chatId: chatId,
                    messageId: msg.id,
                    file: file,
                    isOutgoing: false,
                    isOneToOne: true,
                    isPeerBot: true
                )
                if avatars[key] != nil {
                    if isGroup {
                        BotProfileIndex.shared.markSubbotChat(accountId: accountId, chatId: chatId)
                    }
                    break
                }
            }
        }
    }

    /// Legacy entry point retained for callers/tests that pass unverified chat IDs.
    func scanDownloadedBotAvatars(accountId: Int, chatIds: [Int], client: any CoreClient) async {
        if !hydratedAccounts.contains(accountId) {
            hydrateFromDisk(accountId: accountId)
        }
        let startedGen = accountGenerations[accountId] ?? 0
        let pending = chatIds.filter { chatId in
            let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            let needsIdleUpgrade = persistedByChat[key].map { $0.idleVideoURL == nil && $0.idleWebPURL == nil } ?? true
            return !scannedChats.contains(key) && avatars[key] == nil && needsIdleUpgrade
        }
        guard !pending.isEmpty else { return }

        var verifiedBotChatIds: [Int] = []
        for chatId in pending.prefix(12) {
            guard !Task.isCancelled, (accountGenerations[accountId] ?? 0) == startedGen else { return }
            let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            guard let chat = try? await client.getBasicChatInfo(accountId: accountId, chatId: chatId),
                !chat.isSelfTalk, !chat.isDeviceChat, !chat.isContactRequest,
                chat.chatType == "Single"
                    || (chat.chatType == "Group"
                        && !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chatId)),
                let contactIds = try? await client.request("get_chat_contacts", [accountId, chatId], as: [Int].self)
            else {
                scannedChats.insert(key)
                continue
            }
            let distinct = Set(contactIds)
            let isEligibleGroup = chat.chatType == "Group" && distinct.count == 2 && distinct.contains(1)
            guard chat.chatType == "Single" || isEligibleGroup,
                let peerId = distinct.first(where: { $0 != 1 }),
                let peer = try? await client.peerContact(accountId: accountId, contactId: peerId),
                peer.isBot
            else {
                scannedChats.insert(key)
                continue
            }
            BotProfileIndex.shared.markBotChat(accountId: accountId, chatId: chatId)
            verifiedBotChatIds.append(chatId)
        }
        guard !verifiedBotChatIds.isEmpty else { return }
        await scanDownloadedBotAvatars(accountId: accountId, knownBotChatIds: verifiedBotChatIds, client: client)
    }
}
