import Chatmail
import Foundation
import Observation

/// Manages ephemeral `webxdc-native` `presence` v1 state over `webxdc_realtime` (Iroh) per chat.
@MainActor @Observable final class PresenceStore {
    static let shared = PresenceStore()

    private static let nativeChatsDefaultsKey = "digues.webxdcNative.botChats.v1"

    struct ChatKey: Hashable, Sendable {
        let accountId: Int
        let chatId: Int

        var storageKey: String { "\(accountId):\(chatId)" }
    }

    private struct PeerSessionKey: Hashable, Sendable {
        let chatKey: ChatKey
        let sid: String
    }

    private struct ActiveSessionEntry: Equatable {
        let presence: ActivePresence
        let order: UInt64
    }

    private struct MessageInfoMid: Decodable {
        let rfc724Mid: String
    }

    struct ActivePresence: Sendable, Equatable {
        let kind: PresenceKind
        let label: String?
        let actor: String?
        let ttlMs: Int
        let receivedAt: Date

        var displayText: String? {
            if let label, !label.isEmpty { return label }
            return kind.localizedFallbackLabel
        }
    }

    private struct ChannelBinding {
        let chatKey: ChatKey
        let isBot: Bool
        let isGroup: Bool
    }

    private struct LocalActivity: Equatable {
        let kind: PresenceKind
        let ttlMs: Int
        let expiresAt: Date
    }

    private var activeByChat: [ChatKey: ActivePresence] = [:]
    private var onlineByChat: [ChatKey: Bool] = [:]
    private var nativeFlagByChat: [ChatKey: Bool] = [:]
    @ObservationIgnored private let livePresence: LivePresence
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let idleHysteresisMs: Int
    @ObservationIgnored private var reducersByChat: [ChatKey: PresenceFrameReducer] = [:]
    @ObservationIgnored private var activeBySession: [ChatKey: [String: ActiveSessionEntry]] = [:]
    @ObservationIgnored private var nextActiveOrder: UInt64 = 0
    @ObservationIgnored private var onlineSidsByChat: [ChatKey: Set<String>] = [:]
    @ObservationIgnored private var isAppForeground = true
    @ObservationIgnored private var backgroundGeneration: UInt64 = 0
    @ObservationIgnored private var expiryTasks: [PeerSessionKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var onlineExpiryTasks: [PeerSessionKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var heartbeatTasks: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var idleHysteresisTasks: [PeerSessionKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var syncCoalescers: [ChatKey: Coalescer] = [:]
    @ObservationIgnored private var activeChatIds: Set<ChatKey> = []
    @ObservationIgnored private var joinedHumanChats: Set<ChatKey> = []
    @ObservationIgnored private var bindingsByMessage: [WebxdcStore.Key: ChannelBinding] = [:]
    @ObservationIgnored private var anchorMsgIdByChat: [ChatKey: Int] = [:]
    @ObservationIgnored private var lastScannedBotMediaId: [ChatKey: Int] = [:]
    @ObservationIgnored private var advertisedAtByMessage: [WebxdcStore.Key: Date] = [:]
    @ObservationIgnored private var secondAdvertiseTasks: [WebxdcStore.Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var capabilitiesRefreshTasks: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastCapabilitiesAtByChat: [ChatKey: Date] = [:]
    @ObservationIgnored private var lastFrameAtByChat: [ChatKey: Date] = [:]
    @ObservationIgnored private var avatarIngestTasks: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var requestedDownloads: Set<WebxdcStore.Key> = []
    @ObservationIgnored private var inFlightDownloads: Set<WebxdcStore.Key> = []
    @ObservationIgnored private var pendingDownloadQueue: [ChatKey: [Int]] = [:]
    @ObservationIgnored private var downloadTasks: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var opsByChat: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var selfTagByAccount: [Int: String] = [:]
    @ObservationIgnored private var sidByChat: [ChatKey: String] = [:]
    @ObservationIgnored private var seqByChat: [ChatKey: UInt32] = [:]
    @ObservationIgnored private var localActivityByChat: [ChatKey: LocalActivity] = [:]
    @ObservationIgnored private var lastPublishedByChat: [ChatKey: (kind: PresenceKind, at: Date)] = [:]
    @ObservationIgnored private var refreshTasks: [ChatKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var client: (any CoreClient)?
    @ObservationIgnored private var events: EventDispatcher?
    @ObservationIgnored private var token: UUID?
    @ObservationIgnored private var networkObserver: NSObjectProtocol?

    init(
        livePresence: LivePresence = .shared,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { .now },
        idleHysteresisMs: Int = LivePresence.idleHysteresisMs
    ) {
        self.livePresence = livePresence
        self.defaults = defaults
        self.now = now
        self.idleHysteresisMs = idleHysteresisMs
        if let saved = defaults.stringArray(forKey: Self.nativeChatsDefaultsKey) {
            for raw in saved {
                let parts = raw.split(separator: ":")
                if parts.count == 2, let accountId = Int(parts[0]), let chatId = Int(parts[1]) {
                    nativeFlagByChat[ChatKey(accountId: accountId, chatId: chatId)] = true
                }
            }
        }
    }

    func attach(client: any CoreClient, events: EventDispatcher) {
        guard self.events !== events else { return }
        if let token { self.events?.unregister(token) }
        if let networkObserver { NotificationCenter.default.removeObserver(networkObserver) }
        self.client = client
        self.events = events
        token = events.register { [weak self] in self?.handle($0) }
        networkObserver = NotificationCenter.default.addObserver(
            forName: AppModel.networkStarted, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleNetworkRestarted()
            }
        }
    }

    func forget(accountId: Int) {
        livePresence.forget(accountId: accountId)
        activeByChat = activeByChat.filter { $0.key.accountId != accountId }
        onlineByChat = onlineByChat.filter { $0.key.accountId != accountId }
        nativeFlagByChat = nativeFlagByChat.filter { $0.key.accountId != accountId }
        persistNativeFlags()
        reducersByChat = reducersByChat.filter { $0.key.accountId != accountId }
        activeBySession = activeBySession.filter { $0.key.accountId != accountId }
        onlineSidsByChat = onlineSidsByChat.filter { $0.key.accountId != accountId }
        for (key, task) in expiryTasks where key.chatKey.accountId == accountId { task.cancel() }
        expiryTasks = expiryTasks.filter { $0.key.chatKey.accountId != accountId }
        for (key, task) in onlineExpiryTasks where key.chatKey.accountId == accountId { task.cancel() }
        onlineExpiryTasks = onlineExpiryTasks.filter { $0.key.chatKey.accountId != accountId }
        for (key, task) in heartbeatTasks where key.accountId == accountId { task.cancel() }
        heartbeatTasks = heartbeatTasks.filter { $0.key.accountId != accountId }
        for (key, task) in idleHysteresisTasks where key.chatKey.accountId == accountId { task.cancel() }
        idleHysteresisTasks = idleHysteresisTasks.filter { $0.key.chatKey.accountId != accountId }
        for (key, task) in avatarIngestTasks where key.accountId == accountId { task.cancel() }
        avatarIngestTasks = avatarIngestTasks.filter { $0.key.accountId != accountId }
        for (key, task) in downloadTasks where key.accountId == accountId { task.cancel() }
        downloadTasks = downloadTasks.filter { $0.key.accountId != accountId }
        for (key, task) in refreshTasks where key.accountId == accountId { task.cancel() }
        refreshTasks = refreshTasks.filter { $0.key.accountId != accountId }
        for (key, task) in opsByChat where key.accountId == accountId { task.cancel() }
        opsByChat = opsByChat.filter { $0.key.accountId != accountId }
        pendingDownloadQueue = pendingDownloadQueue.filter { $0.key.accountId != accountId }
        inFlightDownloads = inFlightDownloads.filter { $0.accountId != accountId }
        requestedDownloads = requestedDownloads.filter { $0.accountId != accountId }
        for (key, task) in secondAdvertiseTasks where key.accountId == accountId { task.cancel() }
        secondAdvertiseTasks = secondAdvertiseTasks.filter { $0.key.accountId != accountId }
        for (key, task) in capabilitiesRefreshTasks where key.accountId == accountId { task.cancel() }
        capabilitiesRefreshTasks = capabilitiesRefreshTasks.filter { $0.key.accountId != accountId }
        lastCapabilitiesAtByChat = lastCapabilitiesAtByChat.filter { $0.key.accountId != accountId }
        syncCoalescers = syncCoalescers.filter { $0.key.accountId != accountId }
        activeChatIds = activeChatIds.filter { $0.accountId != accountId }
        joinedHumanChats = joinedHumanChats.filter { $0.accountId != accountId }
        bindingsByMessage = bindingsByMessage.filter { $0.key.accountId != accountId }
        anchorMsgIdByChat = anchorMsgIdByChat.filter { $0.key.accountId != accountId }
        lastScannedBotMediaId = lastScannedBotMediaId.filter { $0.key.accountId != accountId }
        advertisedAtByMessage = advertisedAtByMessage.filter { $0.key.accountId != accountId }
        lastFrameAtByChat = lastFrameAtByChat.filter { $0.key.accountId != accountId }
        selfTagByAccount.removeValue(forKey: accountId)
        sidByChat = sidByChat.filter { $0.key.accountId != accountId }
        seqByChat = seqByChat.filter { $0.key.accountId != accountId }
        localActivityByChat = localActivityByChat.filter { $0.key.accountId != accountId }
        lastPublishedByChat = lastPublishedByChat.filter { $0.key.accountId != accountId }
    }

    func active(accountId: Int, chatId: Int) -> ActivePresence? {
        activeByChat[ChatKey(accountId: accountId, chatId: chatId)]
    }

    /// True when a 1:1 human peer currently has this chat open and is sending live heartbeats.
    func isOnline(accountId: Int, chatId: Int) -> Bool {
        onlineByChat[ChatKey(accountId: accountId, chatId: chatId)] == true
    }

    /// Persisted capability flag so frame 0 already knows whether a 1:1 bot supports `webxdc-native`.
    func hasNativeSupport(accountId: Int, chatId: Int) -> Bool {
        nativeFlagByChat[ChatKey(accountId: accountId, chatId: chatId)] == true
    }

    func markNativeSupported(accountId: Int, chatId: Int) {
        let key = ChatKey(accountId: accountId, chatId: chatId)
        guard nativeFlagByChat[key] != true else { return }
        nativeFlagByChat[key] = true
        persistNativeFlags()
    }

    /// Discovers the dedicated `.presence.xdc` anchor (never advertising `ask` cards or large `.avatar.xdc` packs)
    /// and ingests `.avatar.xdc` packs in a separate task so avatar decoding never delays joining.
    func syncBotChat(accountId: Int, chatId: Int, isBot: Bool, isGroup: Bool) {
        guard isBot, !isGroup, let client else { return }
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        activeChatIds.insert(chatKey)
        let coalescer = syncCoalescers[chatKey] ?? Coalescer()
        syncCoalescers[chatKey] = coalescer

        coalescer.run { [weak self] in
            guard let self, self.activeChatIds.contains(chatKey) else { return }
            guard
                let mediaIds = try? await client.request(
                    "get_chat_media", [accountId, chatId, "Webxdc", nil as String?, nil as String?], as: [Int].self),
                !mediaIds.isEmpty,
                self.activeChatIds.contains(chatKey)
            else { return }

            let newestMediaId = mediaIds.last
            if let newestMediaId,
                self.lastScannedBotMediaId[chatKey] == newestMediaId,
                let knownAnchor = self.anchorMsgIdByChat[chatKey]
            {
                await self.bindAndAdvertise(
                    chatKey: chatKey, messageId: knownAnchor, isBot: isBot, isGroup: isGroup, force: false)
                return
            }

            // Scan newest-first in batches so an old dedicated `.presence.xdc` anchor or `.avatar.xdc` pack is never
            // lost behind ask/task cards. Only cache `lastScannedBotMediaId` when every scanned item was downloaded.
            let orderedIds = Array(mediaIds.reversed())
            var presenceAnchorId: Int? = self.anchorMsgIdByChat[chatKey]
            var avatarCandidates: [ChatMessage] = []
            var foundAnyNative = false
            var sawUndownloaded = false

            guard
                let chatContacts = try? await client.request("get_chat_contacts", [accountId, chatId], as: [Int].self)
            else { return }
            let distinctContacts = Set(chatContacts)
            let isEligibleMembership: Bool =
                if isGroup {
                    distinctContacts.count == 2 && distinctContacts.contains(1)
                } else {
                    // Delta Chat `get_chat_contacts` omits SELF (1) for Single chats.
                    distinctContacts.count == 1 || (distinctContacts.count == 2 && distinctContacts.contains(1))
                }
            guard isEligibleMembership,
                let botContactId = distinctContacts.first(where: { $0 != 1 }),
                let botPeer = try? await client.peerContact(accountId: accountId, contactId: botContactId),
                botPeer.isBot
            else { return }

            var offset = 0
            while offset < orderedIds.count && (presenceAnchorId == nil || avatarCandidates.isEmpty) {
                let batch = Array(orderedIds[offset..<min(offset + 32, orderedIds.count)])
                offset += batch.count
                guard
                    let byId = try? await client.getMessages(accountId: accountId, messageIds: batch),
                    self.activeChatIds.contains(chatKey)
                else { return }

                for id in batch {
                    guard case .message(let message) = byId[id], !message.isOutgoing,
                        message.sender.id == botContactId
                    else { continue }
                    if (message.downloadState ?? "Done") != "Done" || message.file == nil {
                        sawUndownloaded = true
                        continue
                    }
                    let resolved = await WebxdcNativeStore.shared.load(
                        accountId: accountId, messageId: message.id, file: message.file)
                    guard self.activeChatIds.contains(chatKey) else { return }
                    guard let resolved else { continue }
                    foundAnyNative = true
                    if resolved == .presenceV1, presenceAnchorId == nil {
                        presenceAnchorId = message.id
                    } else if resolved == .botAvatarV1, avatarCandidates.count < 4 {
                        avatarCandidates.append(message)
                    }
                }
            }
            if let newestMediaId, !sawUndownloaded {
                self.lastScannedBotMediaId[chatKey] = newestMediaId
            }

            if foundAnyNative {
                self.markNativeSupported(accountId: accountId, chatId: chatId)
            }

            if let anchorId = presenceAnchorId {
                await self.bindAndAdvertise(
                    chatKey: chatKey, messageId: anchorId, isBot: isBot, isGroup: isGroup, force: false)
            }

            // Decode/ingest avatar packs independently so heavy WebP/Lottie decoding never blocks realtime join.
            guard self.activeChatIds.contains(chatKey), !avatarCandidates.isEmpty else { return }
            self.avatarIngestTasks[chatKey]?.cancel()
            self.avatarIngestTasks[chatKey] = Task {
                for avatarMsg in avatarCandidates {
                    guard !Task.isCancelled else { return }
                    await BotAvatarStore.shared.ingest(
                        accountId: accountId,
                        chatId: chatId,
                        messageId: avatarMsg.id,
                        file: avatarMsg.file,
                        isOutgoing: false,
                        isOneToOne: true,
                        isPeerBot: true
                    )
                }
            }
        }
    }

    /// Joins (or leaves) an accepted 1:1 human Live Status channel when the chat is open and opted in.
    @discardableResult
    func syncHumanChat(
        accountId: Int, chatId: Int, isBot: Bool, isGroup: Bool, isAccepted: Bool, ephemeralTimer: Int? = nil
    ) -> Task<Void, Never>? {
        guard !isBot, !isGroup, isAccepted, let client else { return nil }
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        if let ephemeralTimer, ephemeralTimer > 0 {
            leave(accountId: accountId, chatId: chatId)
            return nil
        }
        guard !livePresence.isExplicitlyDisabled(accountId: accountId, chatId: chatId) else {
            leave(accountId: accountId, chatId: chatId)
            return nil
        }
        activeChatIds.insert(chatKey)
        guard isAppForeground else { return nil }
        let gen = backgroundGeneration
        let coalescer = syncCoalescers[chatKey] ?? Coalescer()
        syncCoalescers[chatKey] = coalescer

        return coalescer.run { [weak self] in
            guard let self, self.isAppForeground, self.backgroundGeneration == gen,
                self.activeChatIds.contains(chatKey),
                !self.livePresence.isExplicitlyDisabled(accountId: accountId, chatId: chatId)
            else { return }
            let timer: Int
            if let ephemeralTimer {
                timer = ephemeralTimer
            } else {
                guard
                    let readTimer = try? await client.request(
                        "get_chat_ephemeral_timer", [accountId, chatId], as: Int.self)
                else {
                    self.leave(accountId: accountId, chatId: chatId)
                    return
                }
                timer = readTimer
            }
            guard timer == 0 else {
                self.leave(accountId: accountId, chatId: chatId)
                return
            }
            guard self.isAppForeground, self.backgroundGeneration == gen,
                self.activeChatIds.contains(chatKey),
                !self.livePresence.isExplicitlyDisabled(accountId: accountId, chatId: chatId)
            else { return }
            guard let selfTag = await self.resolveSelfTag(accountId: accountId),
                self.isAppForeground, self.backgroundGeneration == gen,
                self.activeChatIds.contains(chatKey)
            else { return }

            guard
                let candidates = await self.discoverHumanAnchors(
                    accountId: accountId, chatId: chatId, selfTag: selfTag, client: client)
            else { return }
            guard self.isAppForeground, self.backgroundGeneration == gen,
                self.activeChatIds.contains(chatKey),
                !self.livePresence.isExplicitlyDisabled(accountId: accountId, chatId: chatId)
            else { return }

            if !self.livePresence.isEnabled(accountId: accountId, chatId: chatId) {
                guard
                    candidates.contains(where: {
                        $0.isOutgoing && self.livePresence.canAdoptAnchor(timestamp: $0.timestamp)
                    }),
                    self.livePresence.adoptIfUnset(accountId: accountId, chatId: chatId)
                else {
                    self.leave(accountId: accountId, chatId: chatId)
                    return
                }
            }

            if let winner = LivePresence.chooseAnchor(candidates: candidates) {
                // Already joined on this exact anchor: skip re-advertising and heartbeat restart on every new message.
                if self.joinedHumanChats.contains(chatKey), self.anchorMsgIdByChat[chatKey] == winner.messageId {
                    return
                }
                let needsForce = !self.joinedHumanChats.contains(chatKey)
                await self.bindHumanAnchor(chatKey: chatKey, messageId: winner.messageId, force: needsForce, generation: gen)
                return
            }

            // No anchor in the chat: send one at most once per 24h while no disappearing timer is set.
            guard self.livePresence.canSendAnchor(accountId: accountId, chatId: chatId) else { return }
            if let sentId = await self.sendLiveStatusAnchor(accountId: accountId, chatId: chatId, client: client) {
                guard self.isAppForeground, self.backgroundGeneration == gen,
                    self.activeChatIds.contains(chatKey),
                    self.livePresence.isEnabled(accountId: accountId, chatId: chatId)
                else { return }
                await self.bindHumanAnchor(chatKey: chatKey, messageId: sentId, force: true, generation: gen)
            }
        }
    }

    /// Toggles Live Status for a 1:1 human chat from Contact Info; sends an anchor immediately if none exists.
    func setLiveStatusEnabled(
        _ enabled: Bool, accountId: Int, chatId: Int, ephemeralTimer: Int?, isAccepted: Bool = true
    ) async {
        livePresence.setEnabled(enabled, accountId: accountId, chatId: chatId)
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        guard enabled else {
            leave(accountId: accountId, chatId: chatId)
            return
        }
        guard isAccepted, let client else { return }
        let resolvedTimer: Int
        if let ephemeralTimer {
            resolvedTimer = ephemeralTimer
        } else {
            guard
                let readTimer = try? await client.request(
                    "get_chat_ephemeral_timer", [accountId, chatId], as: Int.self)
            else { return }
            resolvedTimer = readTimer
        }
        guard resolvedTimer == 0 else { return }
        guard let selfTag = await resolveSelfTag(accountId: accountId) else { return }
        guard
            let candidates = await discoverHumanAnchors(
                accountId: accountId, chatId: chatId, selfTag: selfTag, client: client)
        else { return }
        guard livePresence.isEnabled(accountId: accountId, chatId: chatId) else { return }
        if candidates.isEmpty, livePresence.canSendAnchor(accountId: accountId, chatId: chatId) {
            _ = await sendLiveStatusAnchor(accountId: accountId, chatId: chatId, client: client)
        }
        if activeChatIds.contains(chatKey), isAppForeground {
            syncHumanChat(
                accountId: accountId, chatId: chatId, isBot: false, isGroup: false,
                isAccepted: isAccepted, ephemeralTimer: resolvedTimer)
        }
    }

    /// True when the peer has already sent a verified `.presenceV1` anchor in this 1:1 human chat.
    func hasPeerLiveStatusAnchor(accountId: Int, chatId: Int) async -> Bool {
        guard let client,
            let mediaIds = try? await client.request(
                "get_chat_media", [accountId, chatId, "Webxdc", nil as String?, nil as String?], as: [Int].self),
            !mediaIds.isEmpty
        else { return false }
        let batch = Array(mediaIds.reversed().prefix(32))
        guard let byId = try? await client.getMessages(accountId: accountId, messageIds: batch) else { return false }
        for id in batch {
            guard case .message(let message) = byId[id], !message.isOutgoing,
                (message.downloadState ?? "Done") == "Done",
                let file = message.file, FileManager.default.fileExists(atPath: file)
            else { continue }
            if await WebxdcNativeStore.shared.load(accountId: accountId, messageId: message.id, file: file) == .presenceV1 {
                return true
            }
        }
        return false
    }

    /// Publishes local human activity (`typing`, `recording_voice`, `uploading`, `idle`) over the joined channel.
    func publish(kind: PresenceKind, accountId: Int, chatId: Int) {
        guard !kind.isBotOnly else { return }
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        guard joinedHumanChats.contains(chatKey),
            livePresence.isEnabled(accountId: accountId, chatId: chatId),
            let anchorId = anchorMsgIdByChat[chatKey]
        else { return }

        if kind == .idle {
            refreshTasks.removeValue(forKey: chatKey)?.cancel()
            lastPublishedByChat.removeValue(forKey: chatKey)
            guard localActivityByChat.removeValue(forKey: chatKey) != nil else { return }
            enqueueSend(chatKey: chatKey, anchorId: anchorId, kind: .idle, ttlMs: nil)
            return
        }

        let ttlMs: Int
        let throttle: TimeInterval
        let autoRefresh: Bool
        switch kind {
        case .typing:
            ttlMs = 6_000
            throttle = 4.0
            autoRefresh = false
        case .recordingVoice, .recordingVideo, .choosingSticker, .choosingGif:
            ttlMs = 6_000
            throttle = 4.0
            autoRefresh = true
        case .uploading, .uploadingPhoto, .uploadingVideo, .uploadingFile:
            ttlMs = 15_000
            throttle = 10.0
            autoRefresh = true
        case .idle, .thinking, .searching, .working, .waitingForUser, .speaking, .done, .error:
            return
        }

        let currentTime = now()
        localActivityByChat[chatKey] = LocalActivity(
            kind: kind, ttlMs: ttlMs, expiresAt: currentTime.addingTimeInterval(Double(ttlMs) / 1_000.0))
        if let last = lastPublishedByChat[chatKey], last.kind == kind,
            currentTime.timeIntervalSince(last.at) < throttle
        {
            return
        }
        lastPublishedByChat[chatKey] = (kind, currentTime)
        enqueueSend(chatKey: chatKey, anchorId: anchorId, kind: kind, ttlMs: ttlMs)

        refreshTasks.removeValue(forKey: chatKey)?.cancel()
        if autoRefresh {
            refreshTasks[chatKey] = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(throttle)) } catch { return }
                    guard let self, !Task.isCancelled,
                        self.joinedHumanChats.contains(chatKey),
                        self.localActivityByChat[chatKey]?.kind == kind,
                        let currentAnchor = self.anchorMsgIdByChat[chatKey]
                    else { return }
                    let refreshedAt = self.now()
                    self.localActivityByChat[chatKey] = LocalActivity(
                        kind: kind, ttlMs: ttlMs, expiresAt: refreshedAt.addingTimeInterval(Double(ttlMs) / 1_000.0))
                    self.lastPublishedByChat[chatKey] = (kind, refreshedAt)
                    self.enqueueSend(chatKey: chatKey, anchorId: currentAnchor, kind: kind, ttlMs: ttlMs)
                }
            }
        }
    }

    /// Updates whether the app is in the foreground. Going to background immediately suspends human Live Status
    /// even when core IO remains active (e.g. during a call or location sharing).
    func setAppForeground(_ isForeground: Bool) {
        guard isAppForeground != isForeground else { return }
        isAppForeground = isForeground
        if !isForeground {
            backgroundGeneration &+= 1
            suspendAll()
        } else {
            let humanChats = activeChatIds.filter { chatKey in
                if let anchorId = anchorMsgIdByChat[chatKey],
                    let binding = bindingsByMessage[WebxdcStore.Key(accountId: chatKey.accountId, messageId: anchorId)],
                    binding.isBot
                {
                    return false
                }
                return livePresence.isEnabled(accountId: chatKey.accountId, chatId: chatKey.chatId)
                    && !joinedHumanChats.contains(chatKey)
            }
            for chatKey in humanChats {
                syncHumanChat(
                    accountId: chatKey.accountId, chatId: chatKey.chatId, isBot: false, isGroup: false,
                    isAccepted: true)
            }
        }
    }

    /// Sends `idle` / `away` and leaves every joined human channel when IO is stopping for background.
    func suspendAll() {
        backgroundGeneration &+= 1
        let humanKeys = Array(joinedHumanChats)
        for chatKey in humanKeys {
            joinedHumanChats.remove(chatKey)
            refreshTasks.removeValue(forKey: chatKey)?.cancel()
            heartbeatTasks.removeValue(forKey: chatKey)?.cancel()
            clearPeerSessions(for: chatKey)
            let hadLocal = localActivityByChat.removeValue(forKey: chatKey) != nil
            lastPublishedByChat.removeValue(forKey: chatKey)
            guard let anchorId = anchorMsgIdByChat[chatKey] else { continue }
            let msgKey = WebxdcStore.Key(accountId: chatKey.accountId, messageId: anchorId)
            advertisedAtByMessage.removeValue(forKey: msgKey)
            secondAdvertiseTasks.removeValue(forKey: msgKey)?.cancel()
            enqueueLeave(
                chatKey: chatKey, anchorId: anchorId, sendIdleFirst: hadLocal, sendAwayFirst: true,
                requireInactive: false)
        }
    }

    /// Suspends every joined human channel and waits up to `timeout` for queued `away` + `leave` ops before `stop_io`.
    func suspendAllAndWait(timeout: Duration = .seconds(5)) async {
        if !joinedHumanChats.isEmpty {
            suspendAll()
        }
        let pendingOps = Array(opsByChat.values)
        guard !pendingOps.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for op in pendingOps {
                    await op.value
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Triggers bounded, session-deduped downloads for pending `webxdc-native` pre-messages in a 1:1 bot chat.
    func downloadPendingNativeApps(accountId: Int, chatId: Int, messageIds: Set<Int>) {
        guard let client, !messageIds.isEmpty else { return }
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        let eligible = Array(
            messageIds
                .sorted(by: >)
                .filter { id in
                    let key = WebxdcStore.Key(accountId: accountId, messageId: id)
                    return !requestedDownloads.contains(key) && !inFlightDownloads.contains(key)
                }
                .prefix(4)
        )
        guard !eligible.isEmpty else { return }
        var queue = pendingDownloadQueue[chatKey] ?? []
        for id in eligible where !queue.contains(id) {
            queue.append(id)
        }
        pendingDownloadQueue[chatKey] = queue
        guard downloadTasks[chatKey] == nil else { return }
        downloadTasks[chatKey] = Task { [weak self] in
            defer { self?.downloadTasks.removeValue(forKey: chatKey) }
            while let self, !Task.isCancelled {
                guard var queue = self.pendingDownloadQueue[chatKey], !queue.isEmpty else {
                    self.pendingDownloadQueue.removeValue(forKey: chatKey)
                    return
                }
                let id = queue.removeFirst()
                self.pendingDownloadQueue[chatKey] = queue
                let key = WebxdcStore.Key(accountId: accountId, messageId: id)
                guard !self.requestedDownloads.contains(key), !self.inFlightDownloads.contains(key) else { continue }
                self.inFlightDownloads.insert(key)
                do {
                    try await client.downloadFullMessage(accountId: accountId, messageId: id)
                    self.inFlightDownloads.remove(key)
                    if !Task.isCancelled {
                        self.requestedDownloads.insert(key)
                    }
                } catch {
                    // Transient failure or cancellation leaves the id eligible for retry on the next visit.
                    self.inFlightDownloads.remove(key)
                }
            }
        }
    }

    /// Leaves active `webxdc_realtime` channels for a chat when leaving the conversation.
    func leave(accountId: Int, chatId: Int) {
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        activeChatIds.remove(chatKey)
        let wasJoinedHuman = joinedHumanChats.remove(chatKey) != nil
        heartbeatTasks.removeValue(forKey: chatKey)?.cancel()
        refreshTasks.removeValue(forKey: chatKey)?.cancel()
        avatarIngestTasks.removeValue(forKey: chatKey)?.cancel()
        downloadTasks.removeValue(forKey: chatKey)?.cancel()
        pendingDownloadQueue.removeValue(forKey: chatKey)
        clearPeerSessions(for: chatKey)
        reducersByChat.removeValue(forKey: chatKey)
        let hadLocal = localActivityByChat.removeValue(forKey: chatKey) != nil
        lastPublishedByChat.removeValue(forKey: chatKey)

        let anchorId = anchorMsgIdByChat.removeValue(forKey: chatKey)
        lastScannedBotMediaId.removeValue(forKey: chatKey)
        capabilitiesRefreshTasks.removeValue(forKey: chatKey)?.cancel()
        lastCapabilitiesAtByChat.removeValue(forKey: chatKey)
        if let anchorId {
            let msgKey = WebxdcStore.Key(accountId: accountId, messageId: anchorId)
            bindingsByMessage.removeValue(forKey: msgKey)
            advertisedAtByMessage.removeValue(forKey: msgKey)
            secondAdvertiseTasks.removeValue(forKey: msgKey)?.cancel()
        }
        guard let anchorId else { return }
        enqueueLeave(
            chatKey: chatKey, anchorId: anchorId, sendIdleFirst: wasJoinedHuman && hadLocal,
            sendAwayFirst: wasJoinedHuman, requireInactive: true)
    }

    /// Applies a validated presence event scoped to a peer session `sid` (used by incoming realtime frames and tests).
    func apply(event: PresenceEvent, accountId: Int, chatId: Int, isHuman: Bool = false, sid: String = "") {
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        let sessionKey = PeerSessionKey(chatKey: chatKey, sid: sid)
        lastFrameAtByChat[chatKey] = now()
        expiryTasks.removeValue(forKey: sessionKey)?.cancel()

        if event.kind == .idle {
            if isHuman, idleHysteresisMs > 0, let current = activeBySession[chatKey]?[sid] {
                idleHysteresisTasks.removeValue(forKey: sessionKey)?.cancel()
                let delayMs = idleHysteresisMs
                idleHysteresisTasks[sessionKey] = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    if self.activeBySession[chatKey]?[sid] == current {
                        self.removeActiveSession(chatKey: chatKey, sid: sid)
                    }
                    self.idleHysteresisTasks.removeValue(forKey: sessionKey)
                }
            } else {
                idleHysteresisTasks.removeValue(forKey: sessionKey)?.cancel()
                removeActiveSession(chatKey: chatKey, sid: sid)
            }
            return
        }

        idleHysteresisTasks.removeValue(forKey: sessionKey)?.cancel()
        nextActiveOrder &+= 1
        let active = ActivePresence(
            kind: event.kind,
            label: event.label,
            actor: event.actor,
            ttlMs: event.ttlMs,
            receivedAt: now()
        )
        let entry = ActiveSessionEntry(presence: active, order: nextActiveOrder)
        var sessions = activeBySession[chatKey] ?? [:]
        sessions[sid] = entry
        if sessions.count > PresenceFrameReducer.maxTrackedSids,
            let oldest = sessions.min(by: { $0.value.order < $1.value.order })?.key, oldest != sid
        {
            sessions.removeValue(forKey: oldest)
            let evictedKey = PeerSessionKey(chatKey: chatKey, sid: oldest)
            expiryTasks.removeValue(forKey: evictedKey)?.cancel()
            idleHysteresisTasks.removeValue(forKey: evictedKey)?.cancel()
        }
        activeBySession[chatKey] = sessions
        recomputeActive(chatKey: chatKey)

        expiryTasks[sessionKey] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(event.ttlMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.activeBySession[chatKey]?[sid] == entry {
                self.removeActiveSession(chatKey: chatKey, sid: sid)
            }
            self.expiryTasks.removeValue(forKey: sessionKey)
        }
    }

    private func clearPeerSessions(for chatKey: ChatKey) {
        for (key, task) in expiryTasks where key.chatKey == chatKey { task.cancel() }
        expiryTasks = expiryTasks.filter { $0.key.chatKey != chatKey }
        for (key, task) in onlineExpiryTasks where key.chatKey == chatKey { task.cancel() }
        onlineExpiryTasks = onlineExpiryTasks.filter { $0.key.chatKey != chatKey }
        for (key, task) in idleHysteresisTasks where key.chatKey == chatKey { task.cancel() }
        idleHysteresisTasks = idleHysteresisTasks.filter { $0.key.chatKey != chatKey }
        activeBySession.removeValue(forKey: chatKey)
        onlineSidsByChat.removeValue(forKey: chatKey)
        activeByChat.removeValue(forKey: chatKey)
        onlineByChat.removeValue(forKey: chatKey)
    }

    private func removeActiveSession(chatKey: ChatKey, sid: String) {
        guard var sessions = activeBySession[chatKey] else { return }
        sessions.removeValue(forKey: sid)
        if sessions.isEmpty {
            activeBySession.removeValue(forKey: chatKey)
        } else {
            activeBySession[chatKey] = sessions
        }
        recomputeActive(chatKey: chatKey)
    }

    private func recomputeActive(chatKey: ChatKey) {
        let newest = activeBySession[chatKey]?.values.max { $0.order < $1.order }?.presence
        if activeByChat[chatKey] != newest {
            activeByChat[chatKey] = newest
        }
    }

    private func recomputeOnline(chatKey: ChatKey) {
        let isOnline = !(onlineSidsByChat[chatKey]?.isEmpty ?? true)
        if isOnline {
            if onlineByChat[chatKey] != true {
                onlineByChat[chatKey] = true
            }
        } else {
            onlineByChat.removeValue(forKey: chatKey)
        }
    }

    /// Waits for all queued serial realtime operations for a chat to drain (used by tests).
    func drainOperations(accountId: Int, chatId: Int) async {
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        await opsByChat[chatKey]?.value
    }

    /// On iOS foreground / IO restart, core destroyed Iroh and generated a new Node ID; clear cached advertisements
    /// and immediately rejoin every currently visible chat.
    func handleNetworkRestarted() {
        advertisedAtByMessage.removeAll()
        for task in secondAdvertiseTasks.values { task.cancel() }
        secondAdvertiseTasks.removeAll()
        for task in capabilitiesRefreshTasks.values { task.cancel() }
        capabilitiesRefreshTasks.removeAll()
        lastCapabilitiesAtByChat.removeAll()

        let visibleBindings = activeChatIds.compactMap { chatKey -> (ChatKey, Int, ChannelBinding)? in
            guard let anchorId = anchorMsgIdByChat[chatKey],
                let binding = bindingsByMessage[WebxdcStore.Key(accountId: chatKey.accountId, messageId: anchorId)]
            else { return nil }
            if !binding.isBot && !livePresence.isEnabled(accountId: chatKey.accountId, chatId: chatKey.chatId) {
                return nil
            }
            return (chatKey, anchorId, binding)
        }
        guard !visibleBindings.isEmpty else { return }
        let gen = backgroundGeneration
        Task { [weak self] in
            // Brief yield so `startIOForAllAccounts()` finishes spinning up core IO before advertising.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self else { return }
            for (chatKey, msgId, binding) in visibleBindings
            where self.activeChatIds.contains(chatKey) && self.anchorMsgIdByChat[chatKey] == msgId {
                if binding.isBot {
                    await self.bindAndAdvertise(
                        chatKey: chatKey, messageId: msgId, isBot: true, isGroup: binding.isGroup, force: true)
                } else if self.isAppForeground, self.backgroundGeneration == gen,
                    self.livePresence.isEnabled(accountId: chatKey.accountId, chatId: chatKey.chatId)
                {
                    await self.bindHumanAnchor(chatKey: chatKey, messageId: msgId, force: true, generation: gen)
                }
            }
        }
    }

    /// Returns `nil` when RPC discovery fails so callers do not send duplicate anchors on transient errors.
    private func discoverHumanAnchors(
        accountId: Int, chatId: Int, selfTag: String, client: any CoreClient
    ) async -> [LivePresence.AnchorCandidate]? {
        guard
            let mediaIds = try? await client.request(
                "get_chat_media", [accountId, chatId, "Webxdc", nil as String?, nil as String?], as: [Int].self)
        else { return nil }
        guard !mediaIds.isEmpty else { return [] }
        let orderedIds = Array(mediaIds.reversed().prefix(64))
        guard let byId = try? await client.getMessages(accountId: accountId, messageIds: orderedIds) else {
            return nil
        }
        var candidates: [LivePresence.AnchorCandidate] = []
        for id in orderedIds {
            guard case .message(let message) = byId[id],
                (message.downloadState ?? "Done") == "Done",
                let file = message.file, FileManager.default.fileExists(atPath: file)
            else { continue }
            guard await WebxdcNativeStore.shared.load(accountId: accountId, messageId: message.id, file: file) == .presenceV1
            else { continue }
            let tag = message.isOutgoing ? selfTag : LivePresence.selfTag(address: message.sender.address)
            candidates.append(
                LivePresence.AnchorCandidate(
                    messageId: message.id, senderTag: tag, timestamp: message.timestamp, isOutgoing: message.isOutgoing))
        }
        return await Self.resolveAnchorTieBreakers(candidates: candidates, accountId: accountId, client: client)
    }

    /// Resolves `rfc724Mid` via `get_message_info_object` only for same-sender candidates tied at their max timestamp.
    static func resolveAnchorTieBreakers(
        candidates: [LivePresence.AnchorCandidate], accountId: Int, client: any CoreClient
    ) async -> [LivePresence.AnchorCandidate] {
        var maxTimestampBySender: [String: Int64] = [:]
        for candidate in candidates {
            if let current = maxTimestampBySender[candidate.senderTag] {
                if candidate.timestamp > current { maxTimestampBySender[candidate.senderTag] = candidate.timestamp }
            } else {
                maxTimestampBySender[candidate.senderTag] = candidate.timestamp
            }
        }
        var tiedIds: Set<Int> = []
        for (senderTag, maxTimestamp) in maxTimestampBySender {
            let tied = candidates.filter { $0.senderTag == senderTag && $0.timestamp == maxTimestamp }
            if tied.count > 1 {
                for candidate in tied { tiedIds.insert(candidate.messageId) }
            }
        }
        guard !tiedIds.isEmpty else { return candidates }
        var midById: [Int: String] = [:]
        for id in tiedIds {
            if let info = try? await client.request(
                "get_message_info_object", [accountId, id], as: MessageInfoMid.self)
            {
                midById[id] = info.rfc724Mid
            }
        }
        return candidates.map { candidate in
            guard let mid = midById[candidate.messageId] else { return candidate }
            return LivePresence.AnchorCandidate(
                messageId: candidate.messageId,
                senderTag: candidate.senderTag,
                timestamp: candidate.timestamp,
                rfc724Mid: mid,
                isOutgoing: candidate.isOutgoing)
        }
    }

    private func sendLiveStatusAnchor(accountId: Int, chatId: Int, client: any CoreClient) async -> Int? {
        guard let url = LivePresence.anchorBundleURL else { return nil }
        // Record before awaiting so overlapping toggles/syncs cannot send a duplicate anchor; roll back on failure.
        let previousSent = livePresence.anchorSentDate(accountId: accountId, chatId: chatId)
        livePresence.recordAnchorSent(accountId: accountId, chatId: chatId)
        let data = MessageData(viewtype: "Webxdc", file: url.path, filename: "live-status.presence.xdc")
        guard let msgId = try? await client.request("send_msg", [accountId, chatId, data], as: Int.self) else {
            livePresence.restoreAnchorSent(previousSent, accountId: accountId, chatId: chatId)
            return nil
        }
        return msgId
    }

    private func resolveSelfTag(accountId: Int) async -> String? {
        if let cached = selfTagByAccount[accountId] { return cached }
        guard let client else { return nil }
        let address: String?
        if let configured = try? await client.getConfig(accountId: accountId, key: "configured_addr"),
            !configured.isEmpty
        {
            address = configured
        } else if let selfContact = try? await client.getContact(accountId: accountId, contactId: 1),
            !selfContact.address.isEmpty
        {
            address = selfContact.address
        } else {
            address = nil
        }
        guard let address else { return nil }
        let tag = LivePresence.selfTag(address: address)
        selfTagByAccount[accountId] = tag
        return tag
    }

    private func bindHumanAnchor(chatKey: ChatKey, messageId: Int, force: Bool, generation: UInt64) async {
        guard isAppForeground, backgroundGeneration == generation else { return }
        joinedHumanChats.insert(chatKey)
        await bindAndAdvertise(chatKey: chatKey, messageId: messageId, isBot: false, isGroup: false, force: force)
        guard isAppForeground, backgroundGeneration == generation,
            joinedHumanChats.contains(chatKey), anchorMsgIdByChat[chatKey] == messageId
        else { return }
        startOnlineHeartbeat(chatKey: chatKey, anchorId: messageId)
    }

    private func startOnlineHeartbeat(chatKey: ChatKey, anchorId: Int) {
        guard isAppForeground else { return }
        enqueueOnline(chatKey: chatKey, anchorId: anchorId, isActive: true)
        heartbeatTasks.removeValue(forKey: chatKey)?.cancel()
        heartbeatTasks[chatKey] = Task { [weak self] in
            // Quick follow-up 2s after join so the peer sees "online" as soon as Iroh finishes handshaking.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !Task.isCancelled, self.isAppForeground,
                self.joinedHumanChats.contains(chatKey),
                self.anchorMsgIdByChat[chatKey] == anchorId
            else { return }
            self.enqueueOnline(chatKey: chatKey, anchorId: anchorId, isActive: true)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(LivePresence.onlineHeartbeatIntervalSeconds))
                } catch { return }
                guard !Task.isCancelled, self.isAppForeground,
                    self.joinedHumanChats.contains(chatKey),
                    self.anchorMsgIdByChat[chatKey] == anchorId
                else { return }
                self.enqueueOnline(chatKey: chatKey, anchorId: anchorId, isActive: true)
            }
        }
    }

    private func applyOnline(isActive: Bool, ttlMs: Int, accountId: Int, chatId: Int, sid: String) {
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        let sessionKey = PeerSessionKey(chatKey: chatKey, sid: sid)
        onlineExpiryTasks.removeValue(forKey: sessionKey)?.cancel()
        guard isActive else {
            if var sids = onlineSidsByChat[chatKey] {
                sids.remove(sid)
                if sids.isEmpty {
                    onlineSidsByChat.removeValue(forKey: chatKey)
                } else {
                    onlineSidsByChat[chatKey] = sids
                }
            }
            expiryTasks.removeValue(forKey: sessionKey)?.cancel()
            idleHysteresisTasks.removeValue(forKey: sessionKey)?.cancel()
            removeActiveSession(chatKey: chatKey, sid: sid)
            recomputeOnline(chatKey: chatKey)
            return
        }
        var sids = onlineSidsByChat[chatKey] ?? []
        if !sids.contains(sid), sids.count >= PresenceFrameReducer.maxTrackedSids, let evicted = sids.first {
            sids.remove(evicted)
            let evictedKey = PeerSessionKey(chatKey: chatKey, sid: evicted)
            onlineExpiryTasks.removeValue(forKey: evictedKey)?.cancel()
            expiryTasks.removeValue(forKey: evictedKey)?.cancel()
            idleHysteresisTasks.removeValue(forKey: evictedKey)?.cancel()
            removeActiveSession(chatKey: chatKey, sid: evicted)
        }
        sids.insert(sid)
        onlineSidsByChat[chatKey] = sids
        recomputeOnline(chatKey: chatKey)
        onlineExpiryTasks[sessionKey] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(ttlMs)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if var current = self.onlineSidsByChat[chatKey] {
                current.remove(sid)
                if current.isEmpty {
                    self.onlineSidsByChat.removeValue(forKey: chatKey)
                } else {
                    self.onlineSidsByChat[chatKey] = current
                }
            }
            self.recomputeOnline(chatKey: chatKey)
            self.onlineExpiryTasks.removeValue(forKey: sessionKey)
        }
    }

    private func bindAndAdvertise(
        chatKey: ChatKey, messageId: Int, isBot: Bool, isGroup: Bool, force: Bool
    ) async {
        guard let client, activeChatIds.contains(chatKey) else { return }
        if let oldId = anchorMsgIdByChat[chatKey], oldId != messageId {
            let oldKey = WebxdcStore.Key(accountId: chatKey.accountId, messageId: oldId)
            bindingsByMessage.removeValue(forKey: oldKey)
            advertisedAtByMessage.removeValue(forKey: oldKey)
            secondAdvertiseTasks.removeValue(forKey: oldKey)?.cancel()
            _ = try? await client.request("leave_webxdc_realtime", [chatKey.accountId, oldId], as: CoreNull.self)
            guard activeChatIds.contains(chatKey) else { return }
        }

        let msgKey = WebxdcStore.Key(accountId: chatKey.accountId, messageId: messageId)
        bindingsByMessage[msgKey] = ChannelBinding(chatKey: chatKey, isBot: isBot, isGroup: isGroup)
        anchorMsgIdByChat[chatKey] = messageId

        let currentTime = now()
        if !force, let last = advertisedAtByMessage[msgKey], currentTime.timeIntervalSince(last) < 60 {
            return
        }

        do {
            _ = try await client.request(
                "send_webxdc_realtime_advertisement", [chatKey.accountId, messageId], as: CoreNull.self)
            guard activeChatIds.contains(chatKey), anchorMsgIdByChat[chatKey] == messageId else { return }
            advertisedAtByMessage[msgKey] = now()
            if isBot && !isGroup {
                enqueueCapabilities(chatKey: chatKey, anchorId: messageId)
                scheduleCapabilitiesRefresh(chatKey: chatKey, anchorId: messageId)
            }
        } catch {
            return
        }

        // Core's `get_node_addr` can read `home_relay == None` right after Iroh boots; send one follow-up
        // advertisement 3s later if no frame has arrived yet so the peer receives a reachable relay URL.
        let advertisedAt = now()
        secondAdvertiseTasks[msgKey]?.cancel()
        secondAdvertiseTasks[msgKey] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, !Task.isCancelled, self.activeChatIds.contains(chatKey),
                self.anchorMsgIdByChat[chatKey] == messageId
            else { return }
            if !isBot && !self.joinedHumanChats.contains(chatKey) { return }
            if let lastFrame = self.lastFrameAtByChat[chatKey], lastFrame >= advertisedAt { return }
            do {
                _ = try await client.request(
                    "send_webxdc_realtime_advertisement", [chatKey.accountId, messageId], as: CoreNull.self)
                guard !Task.isCancelled, self.activeChatIds.contains(chatKey),
                    self.anchorMsgIdByChat[chatKey] == messageId
                else { return }
                self.advertisedAtByMessage[msgKey] = self.now()
                if isBot && !isGroup {
                    self.enqueueCapabilities(chatKey: chatKey, anchorId: messageId)
                }
            } catch {
                // Keep the previous timestamp so a later sync can retry.
            }
        }
    }

    private func enqueue(chatKey: ChatKey, _ op: @escaping @MainActor () async -> Void) {
        let previous = opsByChat[chatKey]
        opsByChat[chatKey] = Task {
            await previous?.value
            await op()
        }
    }

    private func enqueueSend(chatKey: ChatKey, anchorId: Int, kind: PresenceKind, ttlMs: Int?) {
        enqueue(chatKey: chatKey) { [weak self] in
            guard let self, let client = self.client else { return }
            guard kind == .idle || self.isAppForeground,
                self.joinedHumanChats.contains(chatKey),
                self.anchorMsgIdByChat[chatKey] == anchorId,
                let selfTag = await self.resolveSelfTag(accountId: chatKey.accountId)
            else { return }
            guard kind == .idle || self.isAppForeground,
                self.joinedHumanChats.contains(chatKey), self.anchorMsgIdByChat[chatKey] == anchorId
            else { return }
            await self.sendFrameNow(
                client: client, chatKey: chatKey, anchorId: anchorId, kind: kind, ttlMs: ttlMs, selfTag: selfTag)
        }
    }

    private func enqueueOnline(chatKey: ChatKey, anchorId: Int, isActive: Bool) {
        enqueue(chatKey: chatKey) { [weak self] in
            guard let self, let client = self.client else { return }
            guard !isActive || self.isAppForeground,
                self.joinedHumanChats.contains(chatKey),
                self.anchorMsgIdByChat[chatKey] == anchorId,
                let selfTag = await self.resolveSelfTag(accountId: chatKey.accountId)
            else { return }
            guard !isActive || self.isAppForeground,
                self.joinedHumanChats.contains(chatKey), self.anchorMsgIdByChat[chatKey] == anchorId
            else { return }
            await self.sendOnlineNow(
                client: client, chatKey: chatKey, anchorId: anchorId, isActive: isActive, selfTag: selfTag)
        }
    }

    private func enqueueLeave(
        chatKey: ChatKey, anchorId: Int, sendIdleFirst: Bool, sendAwayFirst: Bool, requireInactive: Bool
    ) {
        enqueue(chatKey: chatKey) { [weak self] in
            guard let self, let client = self.client else { return }
            // Skip if the chat was already rejoined (e.g. fast background -> foreground) before this op ran.
            if self.joinedHumanChats.contains(chatKey) { return }
            if requireInactive, self.activeChatIds.contains(chatKey) { return }
            if let selfTag = self.selfTagByAccount[chatKey.accountId] {
                if sendIdleFirst {
                    await self.sendFrameNow(
                        client: client, chatKey: chatKey, anchorId: anchorId, kind: .idle, ttlMs: nil, selfTag: selfTag)
                }
                if sendAwayFirst {
                    await self.sendOnlineNow(
                        client: client, chatKey: chatKey, anchorId: anchorId, isActive: false, selfTag: selfTag)
                }
            }
            if self.joinedHumanChats.contains(chatKey) { return }
            if requireInactive, self.activeChatIds.contains(chatKey) { return }
            _ = try? await client.request("leave_webxdc_realtime", [chatKey.accountId, anchorId], as: CoreNull.self)
        }
    }

    private func sendOnlineNow(
        client: any CoreClient, chatKey: ChatKey, anchorId: Int, isActive: Bool, selfTag: String
    ) async {
        let sid = sidByChat[chatKey] ?? Self.randomSidHex()
        sidByChat[chatKey] = sid
        let seq = seqByChat[chatKey] ?? 0
        seqByChat[chatKey] = seq &+ 1
        guard let body = LivePresence.encodeOnlinePayload(isActive: isActive, from: selfTag),
            let frame = WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: seq, body: body)
        else { return }
        _ = try? await client.request(
            "send_webxdc_realtime_data", [chatKey.accountId, anchorId, Array(frame)], as: CoreNull.self)
    }

    private func sendFrameNow(
        client: any CoreClient, chatKey: ChatKey, anchorId: Int, kind: PresenceKind, ttlMs: Int?, selfTag: String
    ) async {
        let sid = sidByChat[chatKey] ?? Self.randomSidHex()
        sidByChat[chatKey] = sid
        let seq = seqByChat[chatKey] ?? 0
        seqByChat[chatKey] = seq &+ 1
        guard let body = LivePresence.encodePayload(kind: kind, ttlMs: ttlMs, from: selfTag),
            let frame = WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: seq, body: body)
        else { return }
        _ = try? await client.request(
            "send_webxdc_realtime_data", [chatKey.accountId, anchorId, Array(frame)], as: CoreNull.self)
    }

    /// Enqueues a `capabilities` v1 control frame on the chat's serial op queue so sequence numbers stay ordered.
    private func enqueueCapabilities(chatKey: ChatKey, anchorId: Int) {
        lastCapabilitiesAtByChat[chatKey] = now()
        enqueue(chatKey: chatKey) { [weak self] in
            guard let self, let client = self.client,
                self.activeChatIds.contains(chatKey),
                self.anchorMsgIdByChat[chatKey] == anchorId
            else { return }
            await self.sendCapabilitiesNow(client: client, chatKey: chatKey, anchorId: anchorId)
        }
    }

    /// Periodically refreshes `capabilities` v1 (every 180s, inside the 300s TTL) while a 1:1 bot chat stays open.
    private func scheduleCapabilitiesRefresh(chatKey: ChatKey, anchorId: Int) {
        capabilitiesRefreshTasks[chatKey]?.cancel()
        capabilitiesRefreshTasks[chatKey] = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(180)) } catch { return }
                guard let self, !Task.isCancelled,
                    self.activeChatIds.contains(chatKey),
                    self.anchorMsgIdByChat[chatKey] == anchorId
                else { return }
                self.enqueueCapabilities(chatKey: chatKey, anchorId: anchorId)
            }
        }
    }

    /// Advertises advisory native control support over the 1:1 bot's `.presence.xdc` realtime topic.
    private func sendCapabilitiesNow(
        client: any CoreClient, chatKey: ChatKey, anchorId: Int
    ) async {
        struct CapabilitiesPayload: Encodable {
            let v: Int
            let t: String
            let controls: [String: [Int]]
            let ttlMs: Int
        }
        let sid = sidByChat[chatKey] ?? Self.randomSidHex()
        sidByChat[chatKey] = sid
        let seq = seqByChat[chatKey] ?? 0
        seqByChat[chatKey] = seq &+ 1
        let payload = CapabilitiesPayload(
            v: 1,
            t: "capabilities",
            controls: WebxdcNativeType.advertisedControls,
            ttlMs: 300_000
        )
        guard let body = try? JSONEncoder().encode(payload),
            let frame = WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: seq, body: body)
        else { return }
        _ = try? await client.request(
            "send_webxdc_realtime_data", [chatKey.accountId, anchorId, Array(frame)], as: CoreNull.self)
    }

    private nonisolated static func randomSidHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func persistNativeFlags() {
        let keys = nativeFlagByChat.compactMap { $0.value ? $0.key.storageKey : nil }.sorted()
        defaults.set(keys, forKey: Self.nativeChatsDefaultsKey)
    }

    func handle(_ event: CoreEvent) {
        if event.kind == .webxdcRealtimeAdvertisementReceived, let messageId = event.msgId {
            // Peer may have restarted with a new Iroh identity; reciprocate at most once per 60s and only if
            // no peer frame has arrived since our last advertisement (prevents infinite advertisement ping-pong).
            let msgKey = WebxdcStore.Key(accountId: event.contextId, messageId: messageId)
            guard let binding = bindingsByMessage[msgKey], activeChatIds.contains(binding.chatKey) else { return }
            if !binding.isBot && !joinedHumanChats.contains(binding.chatKey) { return }
            let currentTime = now()
            let lastAd = advertisedAtByMessage[msgKey]
            let alreadyConnected =
                if let lastAd, let lastFrame = lastFrameAtByChat[binding.chatKey] {
                    lastFrame >= lastAd
                } else {
                    false
                }
            let cooldown: TimeInterval = binding.isBot ? 10 : 60
            let shouldReciprocate = !alreadyConnected && (lastAd.map { currentTime.timeIntervalSince($0) >= cooldown } ?? true)
            if shouldReciprocate {
                advertisedAtByMessage[msgKey] = currentTime
                Task { [weak self] in
                    guard let self, let client = self.client, self.activeChatIds.contains(binding.chatKey) else { return }
                    if !binding.isBot && !self.joinedHumanChats.contains(binding.chatKey) { return }
                    _ = try? await client.request(
                        "send_webxdc_realtime_advertisement", [event.contextId, messageId], as: CoreNull.self)
                }
            }
            // Iroh does not replay broadcasts; immediately re-publish online + active local human activity,
            // or re-advertise capabilities to a reconnected 1:1 bot (throttled to 10s).
            if !binding.isBot {
                enqueueOnline(chatKey: binding.chatKey, anchorId: messageId, isActive: true)
                if let local = localActivityByChat[binding.chatKey] {
                    if currentTime < local.expiresAt {
                        enqueueSend(chatKey: binding.chatKey, anchorId: messageId, kind: local.kind, ttlMs: local.ttlMs)
                    } else {
                        localActivityByChat.removeValue(forKey: binding.chatKey)
                    }
                }
            } else if !binding.isGroup {
                let lastCap = lastCapabilitiesAtByChat[binding.chatKey]
                if lastCap.map({ currentTime.timeIntervalSince($0) >= 10 }) ?? true {
                    enqueueCapabilities(chatKey: binding.chatKey, anchorId: messageId)
                }
            }
            return
        }

        guard event.kind == .webxdcRealtimeData,
            let messageId = event.msgId,
            let data = event.realtimeData
        else { return }
        let msgKey = WebxdcStore.Key(accountId: event.contextId, messageId: messageId)
        guard let binding = bindingsByMessage[msgKey] else { return }
        if !binding.isBot && !joinedHumanChats.contains(binding.chatKey) { return }

        // Handle separate in-chat `online` heartbeats for human chats using the shared per-sid reducer.
        if !binding.isBot {
            guard let selfTag = selfTagByAccount[binding.chatKey.accountId] else { return }
            var reducer = reducersByChat[binding.chatKey] ?? PresenceFrameReducer()
            if let appliedOnline = reducer.applyOnlineFrame(data, ignoreFrom: selfTag) {
                reducersByChat[binding.chatKey] = reducer
                lastFrameAtByChat[binding.chatKey] = now()
                applyOnline(
                    isActive: appliedOnline.heartbeat.isActive, ttlMs: appliedOnline.heartbeat.ttlMs,
                    accountId: binding.chatKey.accountId, chatId: binding.chatKey.chatId, sid: appliedOnline.sid)
                return
            }
            guard let applied = reducer.applyFrame(data, isBot: false, isGroup: binding.isGroup, ignoreFrom: selfTag)
            else { return }
            reducersByChat[binding.chatKey] = reducer
            // Any valid activity frame from the peer also refreshes that peer session's in-chat online state.
            applyOnline(
                isActive: true, ttlMs: LivePresence.onlineTTLMs,
                accountId: binding.chatKey.accountId, chatId: binding.chatKey.chatId, sid: applied.sid)
            apply(
                event: applied.event, accountId: binding.chatKey.accountId, chatId: binding.chatKey.chatId,
                isHuman: true, sid: applied.sid)
            return
        }

        var reducer = reducersByChat[binding.chatKey] ?? PresenceFrameReducer()
        guard let applied = reducer.applyFrame(data, isBot: true, isGroup: binding.isGroup) else { return }
        reducersByChat[binding.chatKey] = reducer
        apply(
            event: applied.event, accountId: binding.chatKey.accountId, chatId: binding.chatKey.chatId,
            isHuman: false, sid: applied.sid)
    }
}
