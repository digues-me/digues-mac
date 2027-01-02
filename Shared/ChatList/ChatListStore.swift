import Chatmail
import SwiftUI

@MainActor @Observable
final class ChatListStore {
    enum Row: Identifiable, Equatable {
        case chat(ChatListItem)
        /// "Archived Chats" row: unread count and the names of the newest archived chats.
        case archive(unread: Int, names: [String])

        var id: String {
            switch self {
            case .chat(let item): "chat-\(item.id)"
            case .archive: "archive"
            }
        }

        var chat: ChatListItem? { if case .chat(let item) = self { item } else { nil } }

        static func == (a: Row, b: Row) -> Bool {
            switch (a, b) {
            case let (.chat(x), .chat(y)):
                x.id == y.id && x.lastUpdated == y.lastUpdated && x.summaryText2 == y.summaryText2
                    && x.summaryText1 == y.summaryText1 && x.freshMessageCounter == y.freshMessageCounter
                    && x.isPinned == y.isPinned && x.isMuted == y.isMuted && x.isArchived == y.isArchived
                    && x.summaryStatus == y.summaryStatus
                    && x.name == y.name && x.color == y.color && x.avatarPath == y.avatarPath
                    && x.isContactRequest == y.isContactRequest
            case let (.archive(u1, n1), .archive(u2, n2)): u1 == u2 && n1 == n2
            default: false
            }
        }
    }

    let accountId: Int
    /// The Archived Chats screen lists only archived chats (DC_GCL_ARCHIVED_ONLY).
    let archived: Bool
    private(set) var rows: [Row] = [] {
        didSet {
            guard !archived else { return }
            let chats = rows.compactMap(\.chat).filter { !$0.isContactRequest }
            let people = chats.filter { $0.chatType == "Single" && !$0.isSelfTalk && !$0.isDeviceTalk && $0.lastUpdated != nil }
            searchSuggestions = Array(
                (people.isEmpty ? chats : people).sorted { ($0.lastUpdated ?? 0) > ($1.lastUpdated ?? 0) }.prefix(20))
        }
    }
    private(set) var directContacts: [Int: Int] = [:]
    private var checkedDirectContactIds: Set<Int> = []
    private var checkedGroupChatIds: Set<Int> = []
    /// Miniature media thumbnails (photo, video, GIF, image file) keyed by chat id for active and archived chats.
    private(set) var mediaPreviews: [Int: ChatListMediaPreview] = [:]
    private(set) var searchSuggestions: [ChatListItem] = []
    private(set) var isLoaded = false
    /// Unread messages in unmuted chats of the whole list, search or not (the Chats tab badge).
    private(set) var unread = 0
    private(set) var error: String?
    /// Shown in the header instead of "Chats" while core isn't connected; nil when online.
    private(set) var connection: Connection?
    private var connectivityTask: Task<Void, Never>?
    private var botAvatarScanTask: Task<Void, Never>?
    private var connectionShownAt: ContinuousClock.Instant?
    let client: any CoreClient
    private let reloader = Coalescer()
    /// Newest archived chats, for the Archived Chats row and its long-press preview.
    private(set) var archivedTop: [ChatListItem] = []
    /// All archived chats for the active profile, so custom folders can show archived chats when not excluded.
    private(set) var archivedChats: [ChatListItem] = []

    /// All chats (active + archived), used by custom folders and the folder chat picker.
    var allChatsIncludingArchived: [ChatListItem] {
        let active = rows.compactMap(\.chat)
        let activeIds = Set(active.map(\.id))
        return active + archivedChats.filter { !activeIds.contains($0.id) }
    }
    /// Bumped by each local edit of `rows`; a load that started before it is stale and dropped.
    private var edits = 0
    /// Chats a running archive or delete is taking out; loads leave them out until core is done with all of them.
    private var leaving: Set<Int> = []
    /// In-flight pin/unpin counts per chat id so a racing reload does not undo the optimistic pinned order.
    private var pendingPins: [Int: Int] = [:]
    /// Cached enriched summaries (places, stickers, and media thumbnails) keyed by `lastMessageId` for this profile.
    private struct CachedSummary {
        let coreSummary: String
        let text: String?
        let mediaPreview: ChatListMediaPreview?
        let refusedCheckPath: String?
        let isAnchorOnly: Bool
    }
    private var summaryCache: [Int: CachedSummary] = [:]
    /// Maps chatId -> silent pack messageId cached in `summaryCache` so edits/deletions in that chat invalidate it.
    @ObservationIgnored private var silentFallbackByChat: [Int: Int] = [:]
    /// Core's last answer for each listed chat; asking it again for every chat costs about 0.35 ms per chat.
    @ObservationIgnored private var itemCache: [Int: ChatListSearch.SearchEntry] = [:]
    /// Chats whose cached item is out of date; nil when all of them are.
    @ObservationIgnored private var dirty: Set<Int>?
    /// The Archived Chats row shows only while pulled down; remembered per profile.
    var archiveHidden: Bool {
        didSet { UserDefaults.standard.set(archiveHidden, forKey: Self.archiveHiddenKey(accountId)) }
    }

    /// Pinned chat ids in fixed display order, top first; seeded from core on first load and persisted per profile.
    private var pinnedOrder: [Int] {
        didSet { UserDefaults.standard.set(pinnedOrder, forKey: Self.pinnedOrderKey(accountId)) }
    }

    init(client: any CoreClient, accountId: Int, archived: Bool = false) {
        self.client = client
        self.accountId = accountId
        self.archived = archived
        archiveHidden = UserDefaults.standard.bool(forKey: Self.archiveHiddenKey(accountId))
        pinnedOrder = UserDefaults.standard.array(forKey: Self.pinnedOrderKey(accountId)) as? [Int] ?? []
    }

    static func archiveHiddenKey(_ accountId: Int) -> String { "archiveHidden.\(accountId)" }
    static func pinnedOrderKey(_ accountId: Int) -> String { "pinnedOrder.\(accountId)" }

    /// Drops what the chat list and its search remember about a removed profile.
    static func forget(accountId: Int, in defaults: UserDefaults) {
        defaults.removeObject(forKey: archiveHiddenKey(accountId))
        defaults.removeObject(forKey: pinnedOrderKey(accountId))
        defaults.removeObject(forKey: ChatListSearch.recentKey(accountId))
    }

    func handle(_ event: CoreEvent) {
        guard event.contextId == accountId || event.kind == .overflow else { return }
        switch event.kind {
        case .chatlistChanged, .incomingMsgBunch: break  // only which chats are listed, and in what order
        case .chatlistItemChanged, .msgsChanged, .incomingMsg, .msgsNoticed, .msgDelivered, .msgRead, .msgFailed,
            .chatModified, .reactionsChanged:
            if let id = event.chatId, id > 0 { dirty?.insert(id) } else { dirty = nil }
        case .unknown("ContactsChanged"):
            // Sent for nearly every incoming message, without saying who. Core names the one-to-one chat itself, but not
            // the groups that show a renamed sender or count a blocked one's messages.
            // shortcut: groups below the first 50 rows wait for the next full load, until CoreEvent carries the contact id
            dirty?.formUnion(rows.prefix(50).compactMap(\.chat).filter { $0.chatType != "Single" }.map(\.id))
        case .overflow:
            dirty = nil
            refreshConnectivity()
        case .connectivityChanged:
            refreshConnectivity()
            return
        default: return
        }
        refresh()
    }

    enum Connection: Equatable, CaseIterable {
        case waitingForNetwork, connecting, updating

        /// Core's DC_CONNECTIVITY_* bands: 1000 not connected, 2000 connecting, 3000 working, 4000 connected.
        init?(connectivity: Int) {
            switch connectivity {
            case ..<2000: self = .waitingForNetwork
            case ..<3000: self = .connecting
            case ..<4000: self = .updating
            default: return nil
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .waitingForNetwork: "Waiting for network…"
            case .connecting: "Connecting…"
            case .updating: "Updating…"
            }
        }
    }

    func refreshConnectivity() {
        guard !archived else { return }
        connectivityTask?.cancel()
        connectivityTask = Task {
            let value: Int
            do { value = try await client.getConnectivity(accountId: accountId) } catch { return }
            let next = Connection(connectivity: value)
            let wait = Self.headerDelay(from: connection, to: next, shownFor: connectionShownAt.map { .now - $0 })
            if wait > .zero {
                do { try await Task.sleep(for: wait) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if connection == nil, next != nil { connectionShownAt = .now }
            connection = next
        }
    }

    /// How long the header waits before showing `next`: core's routine fetches while online (a second or less of
    /// "working") never reach it, and a status it shows stays long enough to read. Moves between statuses are immediate.
    nonisolated static func headerDelay(from current: Connection?, to next: Connection?, shownFor: Duration?) -> Duration {
        let settle = Duration.seconds(1)
        switch (current, next) {
        case (nil, .some): return settle
        case (.some, nil): return max(.zero, settle - (shownFor ?? settle))
        default: return .zero
        }
    }

    /// Reads every chat again: extensions write to the same database without events reaching this process.
    @discardableResult
    func reload() -> Task<Void, Never> {
        dirty = nil
        return refresh()
    }

    /// Reads again only the chats that events named.
    @discardableResult
    func refresh() -> Task<Void, Never> { reloader.run { await self.load() } }

    func item(_ id: Int) -> ChatListItem? { rows.lazy.compactMap(\.chat).first { $0.id == id } }

    func mediaPreview(for chatId: Int) -> ChatListMediaPreview? { mediaPreviews[chatId] }

    func load() async {
        let edit = edits
        let stale = dirty
        dirty = []  // events from here on mark chats for the next load
        if let stale {
            for chatId in stale {
                if let msgId = silentFallbackByChat.removeValue(forKey: chatId) {
                    summaryCache.removeValue(forKey: msgId)
                }
            }
        } else {
            for msgId in silentFallbackByChat.values { summaryCache.removeValue(forKey: msgId) }
            silentFallbackByChat.removeAll()
        }
        var committed = false
        defer { if !committed { dirty = stale.flatMap { dirty?.union($0) } } }
        do {
            let cached = stale.map { stale in itemCache.filter { !stale.contains($0.key) } } ?? [:]
            let flags = archived ? 0x01 : nil  // DC_GCL_ARCHIVED_ONLY
            let entries = try await client.getChatlistEntries(accountId: accountId, listFlags: flags)
            let items = try await self.items(for: entries, cached: cached)
            var archivedEntries: [Int: ChatListSearch.SearchEntry] = [:]
            var archiveRow: Row?
            var allArchived: [ChatListItem] = []
            var archivedPreviews: [Int: ChatListMediaPreview] = [:]
            var top: [ChatListItem] = []
            var chats: [Row] = []
            var retained = Set(pendingPins.keys)
            for id in entries {
                switch items[id]?.entry {
                case .chat(let item):
                    if leaving.contains(item.id) {
                        retained.insert(item.id)
                    } else {
                        chats.append(.chat(item))
                    }
                case .archiveLink(let unread):
                    let loadedArchive = try await archivedItems(cached: cached)
                    archivedEntries = loadedArchive.entries
                    allArchived = loadedArchive.chats
                    archivedPreviews = loadedArchive.previews
                    top = Array(allArchived.prefix(4))
                    archiveRow = .archive(unread: unread, names: top.map(\.name))
                case .error, nil:
                    retained.insert(id)
                }
            }
            // Mid-batch core's archive row names only some of the chats: keep the local one until the batch settles.
            if !leaving.isEmpty, case .archive? = rows.first {
                archiveRow = rows.first
                top = archivedTop
                allArchived = archivedChats
                let archivedIds = Set(allArchived.map(\.id))
                archivedPreviews = mediaPreviews.filter { archivedIds.contains($0.key) }
            }
            let enriched = await enrichSummaries(in: chats, messageTypes: items.compactMapValues(\.lastMessageType))
            chats = enriched.rows
            // Core appends the archive link; it goes on top of the list.
            let reconciledOrder: [Int]? =
                archived
                ? nil
                : Self.reconciledPinnedOrder(
                    pinnedOrder,
                    pinned: chats.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil },
                    retaining: retained)
            let newRows = Self.ordering(
                (archiveRow.map { [$0] } ?? []) + chats, pinnedBy: reconciledOrder ?? pinnedOrder)
            guard edit == edits else { return }
            committed = true
            if let reconciledOrder, reconciledOrder != pinnedOrder { pinnedOrder = reconciledOrder }
            itemCache = items.merging(archivedEntries) { active, _ in active }
            let liveMessageIds = Set(
                chats.compactMap { $0.chat?.lastMessageId } + allArchived.compactMap(\.lastMessageId))
            summaryCache = summaryCache.filter { liveMessageIds.contains($0.key) }
            directContacts = items.compactMapValues(\.contactId)
            archivedTop = top
            archivedChats = allArchived
            let combinedPreviews = archivedPreviews.merging(enriched.previews) { _, active in active }
            if combinedPreviews != mediaPreviews { mediaPreviews = combinedPreviews }
            BotAvatarStore.shared.hydrateFromDisk(accountId: accountId)
            unread = Self.unread(chats)
            if newRows != rows {
                withAnimation(isLoaded ? DiguesMotion.standardSpring : nil) { rows = newRows }
            }
            isLoaded = true
            error = nil
            let singleDirectChats: [(chatId: Int, contactId: Int)] = chats.compactMap { row in
                guard let chat = row.chat,
                    chat.chatType == "Single", !chat.isSelfTalk, !chat.isDeviceTalk, !chat.isContactRequest,
                    let contactId = directContacts[chat.id],
                    !checkedDirectContactIds.contains(contactId)
                else { return nil }
                return (chat.id, contactId)
            }
            let groupChatIdsToCheck = chats.compactMap { row -> Int? in
                guard let chat = row.chat,
                    chat.chatType == "Group",
                    !chat.isContactRequest,
                    !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chat.id),
                    !checkedGroupChatIds.contains(chat.id)
                else { return nil }
                return chat.id
            }
            if !singleDirectChats.isEmpty || !groupChatIdsToCheck.isEmpty {
                botAvatarScanTask?.cancel()
                let acct = accountId
                let rpc = client
                let reloadEdit = edit
                let uncheckedIds = singleDirectChats.map(\.contactId)
                botAvatarScanTask = Task { @MainActor [weak self] in
                    let contacts = uncheckedIds.isEmpty ? [] : await rpc.peerContacts(accountId: acct, ids: uncheckedIds)
                    guard let self, !Task.isCancelled, reloadEdit == self.edits else { return }
                    for contact in contacts {
                        self.checkedDirectContactIds.insert(contact.id)
                    }
                    let botContactIds = Set(contacts.filter(\.isBot).map(\.id))
                    let directBotChatIds =
                        singleDirectChats
                        .filter { botContactIds.contains($0.contactId) }
                        .map(\.chatId)
                    var verifiedSubbotGroupIds: [Int] = []
                    for groupChatId in groupChatIdsToCheck {
                        guard !Task.isCancelled, reloadEdit == self.edits else { return }
                        guard
                            let ids = try? await rpc.request("get_chat_contacts", [acct, groupChatId], as: [Int].self)
                        else { continue }
                        let distinct = Set(ids)
                        if distinct.count > 2 || (distinct.count == 2 && !distinct.contains(1)) {
                            self.checkedGroupChatIds.insert(groupChatId)
                            if BotProfileIndex.shared.isKnownSubbotChat(accountId: acct, chatId: groupChatId) {
                                BotProfileIndex.shared.revokeSubbotChat(accountId: acct, chatId: groupChatId)
                            }
                            continue
                        }
                        if distinct.count == 2, distinct.contains(1),
                            let peerId = distinct.first(where: { $0 != 1 }),
                            let peer = try? await rpc.peerContact(accountId: acct, contactId: peerId)
                        {
                            guard !Task.isCancelled, reloadEdit == self.edits else { return }
                            if peer.isBot {
                                verifiedSubbotGroupIds.append(groupChatId)
                            } else {
                                self.checkedGroupChatIds.insert(groupChatId)
                                if BotProfileIndex.shared.isKnownSubbotChat(accountId: acct, chatId: groupChatId) {
                                    BotProfileIndex.shared.revokeSubbotChat(accountId: acct, chatId: groupChatId)
                                }
                            }
                        } else if distinct.count < 2 {
                            self.checkedGroupChatIds.insert(groupChatId)
                        }
                    }
                    let botChatIds = Array(Set(directBotChatIds + verifiedSubbotGroupIds))
                    guard !botChatIds.isEmpty else { return }
                    for chatId in directBotChatIds {
                        BotProfileIndex.shared.markBotChat(accountId: acct, chatId: chatId)
                    }
                    BotAvatarStore.shared.hydrateFromDisk(accountId: acct)
                    let scannedBatch = Array(botChatIds.prefix(12))
                    await BotAvatarStore.shared.scanDownloadedBotAvatars(
                        accountId: acct, knownBotChatIds: scannedBatch, client: rpc)
                    guard !Task.isCancelled, reloadEdit == self.edits else { return }
                    let scannedSet = Set(scannedBatch)
                    for groupChatId in verifiedSubbotGroupIds where scannedSet.contains(groupChatId) {
                        self.checkedGroupChatIds.insert(groupChatId)
                    }
                }
            }
        } catch {
            guard edit == edits else { return }
            self.error = error.localizedDescription
        }
    }

    /// Core summarizes a captionless place as nothing, `.tgs` stickers as `📎 <fileName>`, static stickers without
    /// emoji, and photos/videos/GIFs with emoji prefixes instead of miniature thumbnails.
    private func enrichSummaries(
        in rows: [Row], messageTypes: [Int: String]
    ) async -> (rows: [Row], previews: [Int: ChatListMediaPreview]) {
        let enriched = await enrichSummaries(
            for: rows.compactMap(\.chat), messageTypes: messageTypes, warmLimit: 15)
        guard !enriched.texts.isEmpty || !enriched.anchorOnlyChats.isEmpty else { return (rows, enriched.previews) }
        let updated = rows.map { row in
            guard let chat = row.chat else { return row }
            if enriched.anchorOnlyChats.contains(chat.id) {
                let changed = Self.patched(
                    chat,
                    [
                        "summaryText1": "",
                        "summaryText2": "",
                        "lastUpdated": NSNull(),
                        "freshMessageCounter": 0,
                    ])
                return changed.map(Row.chat) ?? row
            }
            guard let text = enriched.texts[chat.id], text != chat.summaryText2,
                let changed = Self.patched(chat, ["summaryText2": text])
            else { return row }
            return .chat(changed)
        }
        return (updated, enriched.previews)
    }

    private static func isSilentNativeSummaryCandidate(_ chat: ChatListItem, lastMessageType: String?) -> Bool {
        guard chat.chatType == "Single" || chat.chatType == "Group", !chat.isSelfTalk, !chat.isDeviceTalk else {
            return false
        }
        if lastMessageType == "Webxdc" { return true }
        // Core formats pending Webxdc pre-messages in the chat list as `"📱 <manifest name>"` with `lastMessageType == "Text"`.
        if lastMessageType == "Text", chat.summaryText2.hasPrefix("📱 ") { return true }
        if lastMessageType == "Text" {
            let trimmed = chat.summaryText2.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "/config" || trimmed == "/settings" || trimmed == "/sync" { return true }
        }
        if chat.summaryText2.contains("[Mini App – ") { return true }
        let lower = chat.summaryText2.lowercased()
        return lower.hasSuffix(".avatar.xdc") || lower.hasSuffix(".presence.xdc") || lower.hasSuffix(".config.xdc")
    }

    /// Finds the newest visible message before a silent bot pack so the chat list doesn't display "Bot Avatar" or "📱 Bot Avatar".
    /// Returns nil on RPC failure so a transient read error is never cached as an empty preview.
    private func previousVisibleSummary(in chatId: Int, before messageId: Int) async -> (
        text: String, media: ChatListMediaPreview?, isAnchorOnly: Bool
    )? {
        guard let ids = try? await client.getMessageIds(accountId: accountId, chatId: chatId) else {
            return nil
        }
        let allEarlier: [Int]
        if let index = ids.firstIndex(of: messageId) {
            allEarlier = Array(ids[..<index])
        } else {
            allEarlier = ids.filter { $0 < messageId }
        }
        guard !allEarlier.isEmpty else { return ("", nil, true) }
        let earlier = Array(allEarlier.suffix(16))
        guard let byId = try? await client.getMessages(accountId: accountId, messageIds: earlier) else {
            return nil
        }

        var sawIncomplete = false
        for id in earlier.reversed() {
            guard case .message(let message) = byId[id] else {
                sawIncomplete = true
                continue
            }
            if await WebxdcNativeStore.isSilentApp(message, client: client, accountId: accountId, knownBot: true) {
                continue
            }
            if ChatStore.isHiddenAuxiliaryBotCommand(message, isSingle: true, isPeerBot: true) {
                continue
            }
            let rawSummary =
                (try? await client.request("get_message_summary_text", [accountId, message.id, true, true, 160], as: String.self))
                ?? message.text
            if message.isLocation, rawSummary.isEmpty {
                return (String(localized: "Location"), nil, false)
            }
            if let sticker = message.stickerSummary() {
                return (sticker, nil, false)
            }
            if let media = ChatListMediaSummary.preview(for: message, coreSummary: rawSummary) {
                return (media.text, media.media, false)
            }
            return (rawSummary, nil, false)
        }
        return ("", nil, allEarlier.count <= 16 && !sawIncomplete)
    }

    private func enrichSummaries(
        for chats: [ChatListItem], messageTypes: [Int: String], warmLimit: Int = 0
    ) async -> (texts: [Int: String], previews: [Int: ChatListMediaPreview], anchorOnlyChats: Set<Int>) {
        var candidates: [(chatId: Int, messageId: Int, coreSummary: String, isEmpty: Bool, isSingle: Bool)] = []
        for chat in chats where chat.summaryStatus != 19 {  // not a draft
            guard let msgId = chat.lastMessageId else { continue }
            let isEmpty = chat.summaryText2.isEmpty
            let msgType = messageTypes[chat.id]
            let isSilentCandidate = Self.isSilentNativeSummaryCandidate(chat, lastMessageType: msgType)
            if isEmpty || isSilentCandidate || StickerSummary.isCandidate(chat.summaryText2, lastMessageType: msgType)
                || ChatListMediaSummary.isCandidate(chat.summaryText2, lastMessageType: msgType)
            {
                candidates.append((chat.id, msgId, chat.summaryText2, isEmpty, chat.chatType == "Single"))
            }
        }
        guard !candidates.isEmpty else { return ([:], [:], []) }

        var missing: [Int] = []
        let coreSummaries = Dictionary(candidates.map { ($0.messageId, $0.coreSummary) }, uniquingKeysWith: { _, last in last })
        for candidate in candidates {
            if let cached = summaryCache[candidate.messageId], cached.coreSummary == candidate.coreSummary {
                if let path = cached.refusedCheckPath, LottieSticker.isRefused(path) {
                    summaryCache.removeValue(forKey: candidate.messageId)
                    missing.append(candidate.messageId)
                }
            } else {
                summaryCache.removeValue(forKey: candidate.messageId)
                missing.append(candidate.messageId)
            }
        }

        var provisional: [Int: (text: String, media: ChatListMediaPreview?, isAnchorOnly: Bool)] = [:]
        if !missing.isEmpty {
            let uniqueMissing = Array(Set(missing))
            // A failed read leaves those previews as core gave them without caching the failure.
            if let messages = try? await client.getMessages(accountId: accountId, messageIds: uniqueMissing) {
                let emptyIds = Set(candidates.filter(\.isEmpty).map(\.messageId))
                let singleIds = Set(candidates.filter(\.isSingle).map(\.messageId))
                let chatNames = Dictionary(chats.map { ($0.id, $0.name) }, uniquingKeysWith: { _, last in last })
                for (msgId, result) in messages {
                    guard case .message(let message) = result else { continue }
                    let coreSummary = coreSummaries[msgId] ?? ""
                    if singleIds.contains(msgId)
                        || BotProfileIndex.shared.isKnownBotChat(accountId: accountId, chatId: message.chatId),
                        await WebxdcNativeStore.isSilentApp(message, client: client, accountId: accountId)
                            || (ChatStore.isHiddenAuxiliaryBotCommand(message, isSingle: true, isPeerBot: true)
                                && (PresenceStore.shared.hasNativeSupport(accountId: accountId, chatId: message.chatId)
                                    || BotAvatarStore.shared.avatar(accountId: accountId, chatId: message.chatId) != nil
                                    || BotConfigStore.shared.latestMessageId(accountId: accountId, chatId: message.chatId) != nil))
                    {
                        if let fallback = await previousVisibleSummary(in: message.chatId, before: msgId) {
                            if message.isPendingWebxdcPreMessage {
                                // Pending pre-message: keep provisional so completion re-evaluates the real archive.
                                provisional[msgId] = fallback
                            } else {
                                summaryCache[msgId] = CachedSummary(
                                    coreSummary: coreSummary, text: fallback.text, mediaPreview: fallback.media,
                                    refusedCheckPath: nil, isAnchorOnly: fallback.isAnchorOnly)
                                silentFallbackByChat[message.chatId] = msgId
                            }
                        }
                    } else if singleIds.contains(msgId),
                        await WebxdcNativeStore.isLiveStatusAnchor(
                            message, accountId: accountId, isSingle: true, isPeerBot: false)
                    {
                        let peerName =
                            !message.isOutgoing && !message.sender.displayName.isEmpty
                            ? message.sender.displayName : (chatNames[message.chatId] ?? "")
                        summaryCache[msgId] = CachedSummary(
                            coreSummary: coreSummary,
                            text: LivePresence.serviceText(isOutgoing: message.isOutgoing, peerName: peerName),
                            mediaPreview: nil, refusedCheckPath: nil, isAnchorOnly: false)
                    } else if message.isLocation, emptyIds.contains(msgId) {
                        summaryCache[msgId] = CachedSummary(
                            coreSummary: coreSummary, text: String(localized: "Location"), mediaPreview: nil,
                            refusedCheckPath: nil, isAnchorOnly: false)
                    } else if let sticker = message.stickerSummary() {
                        summaryCache[msgId] = CachedSummary(
                            coreSummary: coreSummary, text: sticker, mediaPreview: nil,
                            refusedCheckPath: message.isLottieSticker ? message.file : nil, isAnchorOnly: false)
                    } else if let media = ChatListMediaSummary.preview(for: message, coreSummary: coreSummary) {
                        summaryCache[msgId] = CachedSummary(
                            coreSummary: coreSummary, text: media.text, mediaPreview: media.media,
                            refusedCheckPath: nil, isAnchorOnly: false)
                    } else if ChatListMediaSummary.isPendingDownload(message) {
                        // Attachment still downloading or not fetched yet: re-check once it arrives.
                    } else {
                        summaryCache[msgId] = CachedSummary(
                            coreSummary: coreSummary, text: nil, mediaPreview: nil, refusedCheckPath: nil,
                            isAnchorOnly: false)
                    }
                }
            }
        }

        var patches: [Int: String] = [:]
        var previews: [Int: ChatListMediaPreview] = [:]
        var anchorOnlyChats: Set<Int> = []
        for candidate in candidates {
            if let pending = provisional[candidate.messageId] {
                patches[candidate.chatId] = pending.text
                if let media = pending.media { previews[candidate.chatId] = media }
                if pending.isAnchorOnly { anchorOnlyChats.insert(candidate.chatId) }
                continue
            }
            guard let cached = summaryCache[candidate.messageId], cached.coreSummary == candidate.coreSummary else { continue }
            if let text = cached.text { patches[candidate.chatId] = text }
            if let media = cached.mediaPreview { previews[candidate.chatId] = media }
            if cached.isAnchorOnly { anchorOnlyChats.insert(candidate.chatId) }
        }

        // Pre-warm only the first screenful of active rows into the tiny 96px thumbnail cache so frame 0 draws
        // without flicker while never holding back publish for offscreen rows, archived chats, or missing blobs.
        if warmLimit > 0 {
            let visiblePreviews = chats.prefix(warmLimit).compactMap { previews[$0.id] }
            let uncached = visiblePreviews.filter {
                ChatListThumbnailCache.cached($0.file) == nil && !ChatListThumbnailCache.hasFailed($0.file)
            }
            if !uncached.isEmpty {
                await Self.warmThumbnails(uncached)
            }
        }
        return (patches, previews, anchorOnlyChats)
    }

    private static func warmThumbnails(_ previews: [ChatListMediaPreview]) async {
        var seen = Set<String>()
        let unique = previews.filter { seen.insert($0.file).inserted }
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            let limit = min(4, unique.count)
            while index < limit {
                let item = unique[index]
                index += 1
                group.addTask { _ = await ChatListThumbnailCache.load(item.file, isVideo: item.isVideo) }
            }
            while await group.next() != nil, index < unique.count {
                let item = unique[index]
                index += 1
                group.addTask { _ = await ChatListThumbnailCache.load(item.file, isVideo: item.isVideo) }
            }
        }
    }

    /// Unread messages in unmuted chats (the default badge).
    static func unread(_ rows: [Row]) -> Int {
        rows.reduce(0) { sum, row in
            guard let chat = row.chat, !chat.isMuted else { return sum }
            return sum + chat.freshMessageCounter
        }
    }

    /// The items of `ids`, asking core only for those not in `cached`. Ids up to 9 are core's own rows (the archive
    /// link), which change without an event, so they are always read.
    private func items(
        for ids: [Int], cached: [Int: ChatListSearch.SearchEntry]
    ) async throws -> [Int: ChatListSearch.SearchEntry] {
        var items = cached.filter { $0.key > 9 }
        let missing = ids.filter { items[$0] == nil }
        if !missing.isEmpty {
            let read = try await client.request(
                "get_chatlist_items_by_entries", [accountId, missing], as: [Int: ChatListSearch.SearchEntry].self)
            items.merge(read) { $1 }
        }
        let listed = Set(ids)
        return items.filter { id, item in
            if case .error = item.entry { return false }  // not cached, so the next load asks again
            return listed.contains(id)
        }
    }

    private func archivedItems(
        cached: [Int: ChatListSearch.SearchEntry]
    ) async throws -> (
        chats: [ChatListItem], previews: [Int: ChatListMediaPreview], entries: [Int: ChatListSearch.SearchEntry]
    ) {
        let ids = try await client.getChatlistEntries(accountId: accountId, listFlags: 0x01)
        guard !ids.isEmpty else { return ([], [:], [:]) }
        let entries = try await items(for: ids, cached: cached)
        let chats = ids.compactMap { entries[$0]?.item }
        let enriched = await enrichSummaries(for: chats, messageTypes: entries.compactMapValues(\.lastMessageType))
        guard !enriched.texts.isEmpty || !enriched.anchorOnlyChats.isEmpty else { return (chats, enriched.previews, entries) }
        let updated = chats.map { chat in
            if enriched.anchorOnlyChats.contains(chat.id) {
                return Self.patched(
                    chat,
                    [
                        "summaryText1": "",
                        "summaryText2": "",
                        "lastUpdated": NSNull(),
                        "freshMessageCounter": 0,
                    ]) ?? chat
            }
            guard let text = enriched.texts[chat.id], text != chat.summaryText2,
                let changed = Self.patched(chat, ["summaryText2": text])
            else { return chat }
            return changed
        }
        return (updated, enriched.previews, entries)
    }

    /// Takes a chat out of the list at once, so a full swipe doesn't snap the row back while core works.
    private func remove(_ chatId: Int, archiving: Bool) {
        guard let existing = rows.lazy.compactMap(\.chat).first(where: { $0.id == chatId }) else { return }
        edits += 1
        let (newRows, top) = Self.removing(
            chatId, from: rows, archivedTop: archivedTop,
            archiving: archiving)
        archivedTop = top
        if archiving, let archivedItem = Self.patched(existing, ["isArchived": true]) {
            archivedChats.removeAll { $0.id == chatId }
            archivedChats.insert(archivedItem, at: 0)
        } else if !archiving {
            archivedChats.removeAll { $0.id == chatId }
        }
        withAnimation(DiguesMotion.standardSpring) { rows = newRows }
        unread = Self.unread(newRows)
    }

    /// The list without `chatId`; archiving also puts the Archived Chats row on top the way core will draw it.
    static func removing(
        _ chatId: Int, from rows: [Row], archivedTop: [ChatListItem],
        archiving: Bool
    ) -> (rows: [Row], archivedTop: [ChatListItem]) {
        var newRows = rows.filter { $0.chat?.id != chatId }
        guard archiving, let chat = rows.lazy.compactMap(\.chat).first(where: { $0.id == chatId }) else {
            return (newRows, archivedTop)
        }
        let top = Array(([chat] + archivedTop).sorted { ($0.lastUpdated ?? 0) > ($1.lastUpdated ?? 0) }.prefix(4))
        var archiveUnread = 0
        if case .archive(let unread, _) = newRows.first { archiveUnread = unread; newRows.removeFirst() }
        // Archiving marks the chat's messages noticed, so the archive's unread count stays the same.
        newRows.insert(.archive(unread: archiveUnread, names: top.map(\.name)), at: 0)
        return (newRows, top)
    }

    /// Shows a flag change at once instead of after the core call and a full reload; that reload confirms it.
    private func show(_ newRows: [Row]?) {
        guard let newRows, newRows != rows else { return }
        edits += 1
        withAnimation(DiguesMotion.standardSpring) { rows = newRows }
        unread = Self.unread(newRows)
    }

    /// `rows` with `fields` set on the chats in `chatIds`.
    nonisolated static func patching(_ chatIds: Set<Int>, in rows: [Row], _ fields: [String: Any]) -> [Row] {
        rows.map { row in
            guard let chat = row.chat, chatIds.contains(chat.id), let changed = patched(chat, fields) else { return row }
            return .chat(changed)
        }
    }

    /// `rows` with the chat pinned or unpinned in core's default position; `setPinned` applies `pinnedOrder` afterward.
    nonisolated static func pinning(_ chatId: Int, _ pinned: Bool, in rows: [Row]) -> [Row]? {
        guard let chat = rows.lazy.compactMap(\.chat).first(where: { $0.id == chatId }),
            let changed = patched(chat, ["isPinned": pinned])
        else { return nil }
        var newRows = rows.filter { $0.chat?.id != chatId }
        let updated = changed.lastUpdated ?? 0
        let index =
            newRows.firstIndex { row in
                guard let other = row.chat else { return false }  // the archive row stays on top
                if other.isPinned != pinned { return !other.isPinned }
                return (other.lastUpdated ?? 0) < updated
            } ?? newRows.endIndex
        newRows.insert(.chat(changed), at: index)
        return newRows
    }

    /// Current pinned ids (core order) reconciled with the saved order: unknown ones go on top, stale ones are dropped
    /// unless listed in `preserved` (e.g. a failed read or in-flight edit whose pin state is not yet settled).
    nonisolated static func reconciledPinnedOrder(
        _ saved: [Int], pinned current: [Int], retaining preserved: Set<Int> = []
    ) -> [Int] {
        let keep = Set(current).union(preserved)
        let known = Set(saved)
        return current.filter { !known.contains($0) && !preserved.contains($0) } + saved.filter { keep.contains($0) }
    }

    /// Applies a reordered subset (e.g. a folder's pinned chats) into the global order, keeping other pinned chats in place.
    nonisolated static func merging(_ subset: [Int], into order: [Int]) -> [Int] {
        let known = Set(order)
        let full = subset.filter { !known.contains($0) } + order
        let moved = Set(subset)
        var next = subset.makeIterator()
        return full.map { moved.contains($0) ? next.next() ?? $0 : $0 }
    }

    /// `rows` with the pinned chats in `order`; pinned chats it doesn't list go first, in core order.
    nonisolated static func ordering(_ rows: [Row], pinnedBy order: [Int]) -> [Row] {
        guard !order.isEmpty else { return rows }
        let rank = Dictionary(order.enumerated().map { ($1, $0 + 1) }, uniquingKeysWith: min)
        var pinned = rows.filter { $0.chat?.isPinned == true }
            .enumerated().sorted {
                (rank[$0.element.chat?.id ?? 0] ?? 0, $0.offset) < (rank[$1.element.chat?.id ?? 0] ?? 0, $1.offset)
            }
            .map(\.element).makeIterator()
        return rows.map { $0.chat?.isPinned == true ? pinned.next() ?? $0 : $0 }
    }

    /// Keeps the pinned chats in the order the user dropped them; a folder subset only swaps its own slots.
    func reorderPinned(_ chatIds: [Int]) {
        guard !archived else { return }
        pinnedOrder = Self.merging(chatIds, into: pinnedOrder)
        show(Self.ordering(rows, pinnedBy: pinnedOrder))
        reload()  // show drops a load already running; this one brings in what it would have
    }

    /// ChatListItem has no public init, so fields are changed through its JSON form.
    nonisolated private static func patched(_ chat: ChatListItem, _ fields: [String: Any]) -> ChatListItem? {
        guard let data = try? JSONEncoder().encode(chat),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        object.merge(fields) { $1 }
        guard let patched = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(ChatListItem.self, from: patched)
    }

    // MARK: Actions (core JSON-RPC; chatmail-swift has no typed wrappers for these yet)

    func setPinned(_ chat: ChatListItem, _ pinned: Bool) {
        if !archived {
            let currentPinned = rows.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil }
            var next = Self.reconciledPinnedOrder(pinnedOrder, pinned: currentPinned)
            next.removeAll { $0 == chat.id }
            if pinned { next.insert(chat.id, at: 0) }
            pinnedOrder = next
        }
        show(Self.pinning(chat.id, pinned, in: rows).map { Self.ordering($0, pinnedBy: pinnedOrder) })
        run("set_chat_visibility", [[accountId, chat.id, pinned ? "Pinned" : "Normal"]], pinning: archived ? nil : chat.id)
    }

    func setArchived(_ chatId: Int, _ archive: Bool) { setArchived([chatId], archive) }

    func setArchived(_ chatIds: [Int], _ archive: Bool) {
        for id in chatIds { remove(id, archiving: archive && !archived) }
        run("set_chat_visibility", chatIds.map { [accountId, $0, archive ? "Archived" : "Normal"] }, removing: chatIds)
    }

    struct MuteDuration: Encodable, Sendable {
        let kind: String
        var duration: Int64?

        /// nil seconds mutes forever; 0 unmutes; positive values mute for that duration.
        init(seconds: Int64?) {
            switch seconds {
            case .none: kind = "Forever"
            case .some(0): kind = "NotMuted"
            case .some(let value): (kind, duration) = ("Until", value)
            }
        }
    }

    func setMuted(_ chat: ChatListItem, _ muted: Bool) {
        setMuted(chat, seconds: muted ? nil : 0)
    }

    /// nil seconds mutes forever; 0 unmutes; positive values mute for that duration.
    func setMuted(_ chat: ChatListItem, seconds: Int64?) {
        show(Self.patching([chat.id], in: rows, ["isMuted": seconds != 0]))
        run("set_chat_mute_duration", [[accountId, chat.id, MuteDuration(seconds: seconds)]])
    }

    func acceptContactRequest(_ chatId: Int) {
        show(Self.patching([chatId], in: rows, ["isContactRequest": false]))
        run("accept_chat", [[accountId, chatId]])
    }

    func blockChat(_ chatId: Int) {
        remove(chatId, archiving: false)
        run("block_chat", [[accountId, chatId]], removing: [chatId])
    }

    func delete(_ chatId: Int) { delete([chatId]) }

    func delete(_ chatIds: [Int]) {
        for id in chatIds { remove(id, archiving: false) }
        run("delete_chat", chatIds.map { [accountId, $0] }, removing: chatIds)
    }

    /// Deletes every clearable message of the chat and keeps the chat (and bot `webxdc-native` anchors).
    func clearHistory(_ chatId: Int) async throws {
        defer { reload() }
        let plan = try await WebxdcNativeStore.clearHistoryPlan(client: client, accountId: accountId, chatId: chatId)
        if !plan.deleteIds.isEmpty { try await client.deleteMessages(accountId: accountId, messageIds: plan.deleteIds) }
        if plan.retainedSilentAnchors {
            _ = try? await client.request("marknoticed_chat", [accountId, chatId], as: CoreNull.self)
        }
    }

    func toggleRead(_ chat: ChatListItem) {
        if chat.freshMessageCounter > 0 {
            markRead([chat.id])
        } else {
            // Core marks the last message fresh again.
            show(Self.patching([chat.id], in: rows, ["freshMessageCounter": 1]))
            run("markfresh_chat", [[accountId, chat.id]])
        }
    }

    func markRead(_ chatIds: [Int]) {
        show(Self.patching(Set(chatIds), in: rows, ["freshMessageCounter": 0]))
        run("marknoticed_chat", chatIds.map { [accountId, $0] })
    }

    func markAllRead() {
        if archived {
            markRead(rows.compactMap(\.chat?.id))
        } else {
            show(Self.patching(Set(rows.compactMap(\.chat?.id)), in: rows, ["freshMessageCounter": 0]))
            run("marknoticed_all_chats", [[accountId]])
        }
    }

    func markArchiveRead() {
        let (client, accountId) = (client, accountId)
        Task {
            let ids = (try? await client.getChatlistEntries(accountId: accountId, listFlags: 0x01)) ?? []
            markRead(ids)
        }
    }

    /// One task makes the calls in order, then reloads once. The reload brings back whatever core kept of `removing`.
    private func run(
        _ method: String, _ calls: [[any Encodable & Sendable]], removing: [Int] = [], pinning: Int? = nil
    ) {
        leaving.formUnion(removing)
        if let pinning { pendingPins[pinning, default: 0] += 1 }
        let client = client
        Task {
            var failure: (any Error)?
            for params in calls {
                do {
                    _ = try await client.request(method, params, as: Int?.self)  // these return null
                } catch {
                    failure = error
                }
            }
            if !removing.isEmpty {
                leaving.subtract(removing)
                edits += 1  // a load that read core mid-batch is stale
            }
            if let pinning {
                let remaining = (pendingPins[pinning] ?? 1) - 1
                if remaining > 0 { pendingPins[pinning] = remaining } else { pendingPins.removeValue(forKey: pinning) }
                edits += 1  // a load that read core before set_chat_visibility landed is stale
            }
            if let failure { self.error = failure.localizedDescription }
            reload()
        }
    }
}

/// Runs at most one reload at a time; requests made meanwhile collapse into one more run.
@MainActor
final class Coalescer {
    private var running: Task<Void, Never>?
    private var pending = false
    private var generation = 0

    /// The returned task ends once this request, and any made while it runs, has been served.
    @discardableResult
    func run(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        if let running { pending = true; return running }
        let started = generation
        let task = Task {
            repeat {
                pending = false
                await work()
            } while pending && generation == started
            if generation == started { running = nil }
        }
        running = task
        return task
    }

    /// Cancels the running work and drops pending requests; the next `run` starts at once.
    func cancel() {
        generation &+= 1
        running?.cancel()
        running = nil
        pending = false
    }
}
