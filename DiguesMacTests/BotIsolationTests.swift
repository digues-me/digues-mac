import Chatmail
import Foundation
import Synchronization
import Testing

@testable import Digues

private final class RecordingBotCoreClient: CoreClient, Sendable {
    private let handlers: [String: @Sendable () throws -> String]
    private let recorded = Mutex<[String]>([])
    private let onMethod: (@Sendable (String) -> Void)?

    init(
        handlers: [String: @Sendable () throws -> String] = [:],
        onMethod: (@Sendable (String) -> Void)? = nil
    ) {
        self.handlers = handlers
        self.onMethod = onMethod
    }

    var methods: [String] {
        recorded.withLock { $0 }
    }

    func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        recorded.withLock { $0.append(method) }
        onMethod?(method)
        if let handler = handlers[method] {
            let raw = try handler()
            return try JSONDecoder().decode(R.self, from: Data(raw.utf8))
        }
        return try await MockRPCClient().request(method, params, as: R.self)
    }
}

@MainActor
struct BotIsolationTests {
    private static func makeTempDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let name = "dev.ondori.Digues.tests.botIsolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    @Test func profileIndexPersistsAndIsolatesAccounts() {
        let (defaults, suiteName) = Self.makeTempDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let index = BotProfileIndex(defaults: defaults)
        #expect(!index.hasBots(accountId: 1))
        #expect(!index.isKnownBotChat(accountId: 1, chatId: 42))

        index.markBotChat(accountId: 1, chatId: 42)
        index.markHasBots(accountId: 2)
        #expect(index.hasBots(accountId: 1))
        #expect(index.isKnownBotChat(accountId: 1, chatId: 42))
        #expect(index.hasBots(accountId: 2))
        #expect(!index.hasBots(accountId: 3))

        let reloaded = BotProfileIndex(defaults: defaults)
        #expect(reloaded.hasBots(accountId: 1))
        #expect(reloaded.isKnownBotChat(accountId: 1, chatId: 42))
        #expect(reloaded.hasBots(accountId: 2))

        reloaded.forget(accountId: 1)
        #expect(!reloaded.hasBots(accountId: 1))
        #expect(!reloaded.isKnownBotChat(accountId: 1, chatId: 42))
        #expect(reloaded.hasBots(accountId: 2))
    }

    @Test func runtimeRegistryStartsEmptyActivatesPerProfileAndPreservesIndexOnReattach() throws {
        let (defaults, suiteName) = Self.makeTempDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let index = BotProfileIndex(defaults: defaults)
        let mock = MockRPCClient()
        let events1 = EventDispatcher(client: mock)
        let registry = BotRuntimeRegistry(profileIndex: index)
        registry.attach(client: mock, events: events1)

        #expect(registry.runtimeIfLoaded(accountId: 10) == nil)
        #expect(registry.cardsRevision(accountId: 10) == 0)
        #expect(registry.activeAccountIds.isEmpty)

        // Events for a human-only profile must not instantiate a runtime.
        let humanEvent = try JSONDecoder().decode(
            CoreEvent.self,
            from: Data(#"{"contextId":20,"event":{"kind":"WebxdcStatusUpdate","msgId":1}}"#.utf8))
        registry.route(humanEvent)
        #expect(registry.runtimeIfLoaded(accountId: 20) == nil)

        _ = registry.ensureRuntime(accountId: 10, client: mock)
        #expect(registry.runtimeIfLoaded(accountId: 10) != nil)
        #expect(registry.runtimeIfLoaded(accountId: 20) == nil)
        #expect(index.hasBots(accountId: 10))

        // Reattaching a new dispatcher resets in-memory runtimes without erasing persisted profile flags.
        let events2 = EventDispatcher(client: mock)
        registry.attach(client: mock, events: events2)
        #expect(registry.runtimeIfLoaded(accountId: 10) == nil)
        #expect(index.hasBots(accountId: 10))

        // A subsequent event for a known bot profile lazily recreates the runtime.
        let botEvent = try JSONDecoder().decode(
            CoreEvent.self,
            from: Data(#"{"contextId":10,"event":{"kind":"WebxdcStatusUpdate","msgId":1}}"#.utf8))
        registry.route(botEvent)
        #expect(registry.runtimeIfLoaded(accountId: 10) != nil)

        registry.forget(accountId: 10, clearSharedCaches: false)
        #expect(registry.runtimeIfLoaded(accountId: 10) == nil)
        #expect(!index.hasBots(accountId: 10))
    }

    @Test func humanOnlyChatListChecksContactsOnceAndSkipsBotAvatarMediaScan() async {
        let accountId = 880_088
        defer { BotProfileIndex.shared.forget(accountId: accountId) }

        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let mock = RecordingBotCoreClient(
            handlers: [
                "get_chatlist_entries": { "[101, 102]" },
                "get_chatlist_items_by_entries": {
                    """
                    {
                        "101": {
                            "kind": "ChatListItem", "id": 101, "name": "Alice", "color": "#876492",
                            "chatType": "Single", "dmChatContact": 10, "lastUpdated": 1000,
                            "summaryText1": "", "summaryText2": "Hi", "summaryStatus": 0,
                            "freshMessageCounter": 0, "isGroup": false, "isDeviceTalk": false,
                            "isSelfTalk": false, "isArchived": false, "isPinned": false,
                            "isMuted": false, "isContactRequest": false
                        },
                        "102": {
                            "kind": "ChatListItem", "id": 102, "name": "Bob", "color": "#3085be",
                            "chatType": "Single", "dmChatContact": 11, "lastUpdated": 900,
                            "summaryText1": "", "summaryText2": "Hey", "summaryStatus": 0,
                            "freshMessageCounter": 0, "isGroup": false, "isDeviceTalk": false,
                            "isSelfTalk": false, "isArchived": false, "isPinned": false,
                            "isMuted": false, "isContactRequest": false
                        }
                    }
                    """
                },
                "get_contacts_by_ids": {
                    """
                    {
                        "10": {
                            "id": 10, "displayName": "Alice", "address": "alice@example.org",
                            "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0
                        },
                        "11": {
                            "id": 11, "displayName": "Bob", "address": "bob@example.org",
                            "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0
                        }
                    }
                    """
                },
            ],
            onMethod: { method in
                if method == "get_contacts_by_ids" {
                    continuation.yield()
                    continuation.finish()
                }
            }
        )

        let store = ChatListStore(client: mock, accountId: accountId)
        await store.reload().value
        var iter = stream.makeAsyncIterator()
        _ = await iter.next()

        // Second reload with the same contacts should not query `get_contacts_by_ids` again.
        await store.reload().value

        #expect(!BotProfileIndex.shared.hasBots(accountId: accountId))
        let methods = mock.methods
        #expect(methods.filter { $0 == "get_contacts_by_ids" }.count == 1)
        #expect(!methods.contains("get_chat_media"))
        #expect(!methods.contains("get_basic_chat_info"))
        #expect(!methods.contains("get_chat_contacts"))
    }
}
