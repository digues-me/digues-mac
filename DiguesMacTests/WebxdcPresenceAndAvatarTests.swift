import Chatmail
import Foundation
import Testing

@testable import Digues

@Suite("WebxdcNative presence v1 and bot-avatar v1")
struct WebxdcPresenceAndAvatarTests {
    @Test func nativeManifestParsesPresenceAndBotAvatar() {
        let presenceData = Data(#"{"schema":1,"type":"presence","version":1}"#.utf8)
        let presence = WebxdcNativeManifest.parse(presenceData)
        #expect(presence.flatMap(WebxdcNativeType.resolve) == .presenceV1)

        let avatarData = Data(#"{"schema":1,"type":"bot-avatar","version":1}"#.utf8)
        let avatar = WebxdcNativeManifest.parse(avatarData)
        #expect(avatar.flatMap(WebxdcNativeType.resolve) == .botAvatarV1)

        let badVersion = Data(#"{"schema":1,"type":"bot-avatar","version":2}"#.utf8)
        #expect(WebxdcNativeManifest.parse(badVersion).flatMap(WebxdcNativeType.resolve) == nil)
    }

    @Test func botAvatarTrustRequiresIncomingOneToOneBot() {
        #expect(
            WebxdcNativeTrust.allows(
                .botAvatarV1, in: .init(isOutgoing: false, isOneToOneChat: true, isPeerBot: true)))
        #expect(
            !WebxdcNativeTrust.allows(
                .botAvatarV1, in: .init(isOutgoing: true, isOneToOneChat: true, isPeerBot: true)))
        #expect(
            !WebxdcNativeTrust.allows(
                .botAvatarV1, in: .init(isOutgoing: false, isOneToOneChat: false, isPeerBot: true)))
        #expect(
            !WebxdcNativeTrust.allows(
                .botAvatarV1, in: .init(isOutgoing: false, isOneToOneChat: true, isPeerBot: false)))
    }

    @Test func presenceFrameRoundTripAndMonotonicSeq() throws {
        let sid = "0123456789abcdef0123456789abcdef"
        let body1 = Data(#"{"v":1,"t":"presence","kind":"thinking","label":"  Checking calendar…\u200E "}"#.utf8)
        let body2 = Data(#"{"v":1,"t":"presence","kind":"working","label":"Running tests","ttlMs":8000}"#.utf8)
        let bodyStale = Data(#"{"v":1,"t":"presence","kind":"error"}"#.utf8)

        let f1 = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 0, body: body1))
        let f2 = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 1, body: body2))
        let fDup = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 1, body: bodyStale))
        let fOld = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 0, body: bodyStale))

        var reducer = PresenceFrameReducer()
        let e1 = reducer.apply(f1, isBot: true, isGroup: false)
        #expect(e1?.kind == .thinking)
        #expect(e1?.label == "Checking calendar…")
        #expect(e1?.ttlMs == 6000)

        let e2 = reducer.apply(f2, isBot: true, isGroup: false)
        #expect(e2?.kind == .working)
        #expect(e2?.label == "Running tests")
        #expect(e2?.ttlMs == 8000)

        #expect(reducer.apply(fDup, isBot: true, isGroup: false) == nil)
        #expect(reducer.apply(fOld, isBot: true, isGroup: false) == nil)
        #expect(reducer.current?.kind == .working)
    }

    @Test func presenceEnforcesBotOnlyKindsAndLabels() {
        let humanTyping = Data(#"{"v":1,"t":"presence","kind":"typing","label":123,"ttlMs":4000}"#.utf8)
        let parsedHuman = PresenceEvent.parse(humanTyping, isBot: false, isGroup: false)
        #expect(parsedHuman?.kind == .typing)
        #expect(parsedHuman?.label == nil)

        let lineSep = Data(#"{"v":1,"t":"presence","kind":"thinking","label":"Line1\u2028Line2"}"#.utf8)
        #expect(PresenceEvent.parse(lineSep, isBot: true, isGroup: false)?.label == "Line1Line2")

        let humanThinking = Data(#"{"v":1,"t":"presence","kind":"thinking"}"#.utf8)
        #expect(PresenceEvent.parse(humanThinking, isBot: false, isGroup: false) == nil)

        let badTTL = Data(#"{"v":1,"t":"presence","kind":"thinking","ttlMs":500}"#.utf8)
        #expect(PresenceEvent.parse(badTTL, isBot: true, isGroup: false) == nil)
    }

    @Test @MainActor func presenceStoreAppliesAndClearsIdle() {
        let store = PresenceStore.shared
        let accountId = 9901
        let chatId = 42
        defer { store.forget(accountId: accountId) }

        store.apply(
            event: PresenceEvent(kind: .thinking, actor: nil, label: "Checking…", ttlMs: 5000),
            accountId: accountId,
            chatId: chatId
        )
        #expect(store.active(accountId: accountId, chatId: chatId)?.kind == .thinking)
        #expect(store.active(accountId: accountId, chatId: chatId)?.displayText == "Checking…")

        store.apply(
            event: PresenceEvent(kind: .idle, actor: nil, label: nil, ttlMs: 5000),
            accountId: accountId,
            chatId: chatId
        )
        #expect(store.active(accountId: accountId, chatId: chatId) == nil)
    }

    @Test func botAvatarManifestValidation() {
        let valid = Data(
            #"{"v":1,"rev":2,"poster":"idle.png","states":{"idle":{"file":"idle.tgs","loop":true},"thinking":{"file":"think.json","loop":true},"working":{"file":"work.webp","loop":true}}}"#
                .utf8)
        let parsed = BotAvatarManifest.parse(valid)
        #expect(parsed?.rev == 2)
        #expect(parsed?.poster == "idle.png")
        #expect(parsed?.states.count == 3)

        let badTraversal = Data(
            #"{"v":1,"rev":1,"poster":"../idle.png","states":{"idle":{"file":"idle.tgs","loop":true}}}"#.utf8)
        #expect(BotAvatarManifest.parse(badTraversal) == nil)

        let badExt = Data(
            #"{"v":1,"rev":1,"poster":"idle.png","states":{"idle":{"file":"idle.gif","loop":true}}}"#.utf8)
        #expect(BotAvatarManifest.parse(badExt) == nil)
    }

    @Test @MainActor func downloadPendingNativeAppsDedupesAndCapsNewestFour() async throws {
        let core = FakeChatCore(singleContactId: 5, isBotPeer: true)
        let events = EventDispatcher(client: core)
        let store = PresenceStore.shared
        let accountId = 9902
        let chatId = 10
        store.attach(client: core, events: events)
        defer { store.forget(accountId: accountId) }

        core.hold("download_full_message#4")
        store.downloadPendingNativeApps(accountId: accountId, chatId: chatId, messageIds: [1, 2, 3, 4, 5, 6])
        // Overlapping call while the batch is in flight must not double-request ids 6..3.
        store.downloadPendingNativeApps(accountId: accountId, chatId: chatId, messageIds: [3, 4, 5, 6])
        try await core.waitUntilHeld("download_full_message#4")
        #expect(core.calls("download_full_message") == 4)
        core.release("download_full_message#4")

        // Next batch after 6..3 succeed must filter out already-requested ids first, then fetch 2 and 1.
        core.hold("download_full_message#6")
        store.downloadPendingNativeApps(accountId: accountId, chatId: chatId, messageIds: [1, 2, 3, 4, 5, 6])
        try await core.waitUntilHeld("download_full_message#6")
        #expect(core.calls("download_full_message") == 6)
        core.release("download_full_message#6")
    }

    @Test @MainActor func clearHistoryPreservesSilentBotPacksAndMarksNoticed() async throws {
        let core = BotClearHistoryCore(isBot: true)
        let peerInfo = PeerInfoStore(client: core, accountId: 1, chatId: 10)
        await peerInfo.clearHistory()

        // Keeps 2 (.presence.xdc), 3 (.avatar.xdc), 4 (.config.xdc), 5 (pending pre-message).
        // Deletes 1 (normal text), 6 (ordinary Mini App), 7 (outgoing .avatar.xdc).
        #expect(core.deletedIds == [1, 6, 7])
        #expect(core.noticedChats == [10])
    }

    @Test @MainActor func chatListClearHistoryPreservesSilentBotPacks() async throws {
        let core = BotClearHistoryCore(isBot: true)
        let list = ChatListStore(client: core, accountId: 1)
        try await list.clearHistory(10)

        #expect(core.deletedIds == [1, 6, 7])
        #expect(core.noticedChats == [10])
    }

    @Test @MainActor func clearHistoryDeletesNothingOnIncompleteRead() async {
        let core = BotClearHistoryCore(isBot: true, omitMessageId: 2)
        let peerInfo = PeerInfoStore(client: core, accountId: 1, chatId: 10)
        await peerInfo.clearHistory()

        #expect(core.deletedIds.isEmpty)
        #expect(core.noticedChats.isEmpty)
    }

    @Test @MainActor func clearHistoryDeletesEverythingInHumanSingleChat() async {
        let core = BotClearHistoryCore(isBot: false)
        let peerInfo = PeerInfoStore(client: core, accountId: 1, chatId: 10)
        await peerInfo.clearHistory()

        #expect(core.deletedIds == [1, 2, 3, 4, 5, 6, 7])
        #expect(core.noticedChats.isEmpty)
    }

    @Test @MainActor func clearHistoryDeletesNothingWhenPeerContactMissing() async {
        let core = BotClearHistoryCore(isBot: true, chatContacts: [1])
        let peerInfo = PeerInfoStore(client: core, accountId: 1, chatId: 10)
        await peerInfo.clearHistory()

        #expect(core.deletedIds.isEmpty)
        #expect(core.noticedChats.isEmpty)
    }

    @Test @MainActor func peerInfoAppsPaneHidesSilentBotPacks() async {
        let core = BotClearHistoryCore(isBot: true)
        let peerInfo = PeerInfoStore(client: core, accountId: 1, chatId: 10)
        await peerInfo.loadNow(isGroup: false, peerId: 5)

        // Only ordinary Mini App (6) and outgoing .avatar.xdc (7) appear in Apps; incoming silent packs are hidden.
        #expect(peerInfo.media[.apps]?.map(\.id) == [7, 6])
    }
}

private final class BotClearHistoryCore: CoreClient, @unchecked Sendable {
    let isBot: Bool
    let omitMessageId: Int?
    let chatContacts: [Int]
    private(set) var deletedIds: [Int] = []
    private(set) var noticedChats: [Int] = []

    init(isBot: Bool, omitMessageId: Int? = nil, chatContacts: [Int] = [1, 5]) {
        self.isBot = isBot
        self.omitMessageId = omitMessageId
        self.chatContacts = chatContacts
    }

    func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        let json: String
        switch method {
        case "get_basic_chat_info":
            json = """
                {"id":10,"name":"Minai","color":"#5A8DEE","chatType":"Single","isEncrypted":true,
                 "isContactRequest":false,"isDeviceChat":false,"isSelfTalk":false,"isMuted":false,
                 "archived":false,"pinned":false,"canSend":true}
                """
        case "get_chat_contacts":
            json = "[\(chatContacts.map(String.init).joined(separator: ","))]"
        case "get_contact":
            let id = params[1] as? Int ?? 5
            json = """
                {"id":\(id),"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE",
                 "status":"","isBlocked":false,"isBot":\(id == 5 ? isBot : false),"lastSeen":0}
                """
        case "get_message_ids":
            json = "[1,2,3,4,5,6,7]"
        case "get_chat_media":
            let viewType = params[2] as? String
            json = viewType == "Webxdc" ? "[2,3,4,6,7]" : "[]"
        case "get_messages":
            let requested = params[1] as? [Int] ?? []
            let specs: [Int: String] = [
                1: """
                {"kind":"message","id":1,"chatId":10,"fromId":5,"text":"Hello","state":10,
                 "timestamp":1,"sortTimestamp":1,"receivedTimestamp":1,"downloadState":"Done",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Text","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                2: """
                {"kind":"message","id":2,"chatId":10,"fromId":5,"text":"","state":10,
                 "timestamp":2,"sortTimestamp":2,"receivedTimestamp":2,"downloadState":"Done",
                 "fileName":"live.presence.xdc",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                3: """
                {"kind":"message","id":3,"chatId":10,"fromId":5,"text":"","state":10,
                 "timestamp":3,"sortTimestamp":3,"receivedTimestamp":3,"downloadState":"Done",
                 "fileName":"mascot.avatar.xdc",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                4: """
                {"kind":"message","id":4,"chatId":10,"fromId":5,"text":"","state":10,
                 "timestamp":4,"sortTimestamp":4,"receivedTimestamp":4,"downloadState":"Done",
                 "fileName":"settings.config.xdc",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                5: """
                {"kind":"message","id":5,"chatId":10,"fromId":5,"text":" [Mini App – 247 KiB]","state":10,
                 "timestamp":5,"sortTimestamp":5,"receivedTimestamp":5,"downloadState":"Available",
                 "fileBytes":253000,"fileName":"Custom Mascot",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Text","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                6: """
                {"kind":"message","id":6,"chatId":10,"fromId":5,"text":"","state":10,
                 "timestamp":6,"sortTimestamp":6,"receivedTimestamp":6,"downloadState":"Done",
                 "fileName":"chess.xdc",
                 "sender":{"id":5,"displayName":"Minai","address":"minai@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
                7: """
                {"kind":"message","id":7,"chatId":10,"fromId":1,"text":"","state":26,
                 "timestamp":7,"sortTimestamp":7,"receivedTimestamp":7,"downloadState":"Done",
                 "fileName":"mascot.avatar.xdc",
                 "sender":{"id":1,"displayName":"Me","address":"me@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """,
            ]
            let entries = requested.compactMap { id -> String? in
                guard id != omitMessageId, let body = specs[id] else { return nil }
                return "\"\(id)\":\(body)"
            }.joined(separator: ",")
            json = "{\(entries)}"
        case "delete_messages":
            deletedIds = params[1] as? [Int] ?? []
            json = "null"
        case "marknoticed_chat":
            if let chatId = params[1] as? Int { noticedChats.append(chatId) }
            json = "null"
        case "get_chatlist_entries":
            json = "[]"
        case "get_chat_ephemeral_timer":
            json = "0"
        case "get_chat_description":
            json = "\"\""
        default:
            json = "null"
        }
        return try JSONDecoder().decode(R.self, from: Data(json.utf8))
    }
}
