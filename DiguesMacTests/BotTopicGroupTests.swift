import Chatmail
import Foundation
import Testing

@testable import Digues

private final class BotTopicMockClient: CoreClient, Sendable {
    private let chatJson: String
    private let contactsJson: String

    init(chatJson: String, contactsJson: String) {
        self.chatJson = chatJson
        self.contactsJson = contactsJson
    }

    func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        switch method {
        case "get_full_chat_by_id":
            return try JSONDecoder().decode(R.self, from: Data(chatJson.utf8))
        case "get_contacts_by_ids":
            return try JSONDecoder().decode(R.self, from: Data(contactsJson.utf8))
        case "get_message_ids", "get_chat_media":
            return try JSONDecoder().decode(R.self, from: Data("[]".utf8))
        case "get_draft":
            return try JSONDecoder().decode(R.self, from: Data("null".utf8))
        default:
            return try await MockRPCClient().request(method, params, as: R.self)
        }
    }
}

@MainActor
@Suite("Bot topic groups and Mac WebXDC card parity")
struct BotTopicGroupTests {
    @Test func twoMemberBotTopicGroupEnablesOneToOneBotModeAndExposesBotPeer() async {
        let client = BotTopicMockClient(
            chatJson: """
                {
                    "id": 401, "name": "Comptabilitat", "chatType": "Group",
                    "color": "#3085be", "isMuted": false, "archived": false, "pinned": false,
                    "isContactRequest": false, "canSend": true, "isSelfTalk": false,
                    "isDeviceChat": false, "contactIds": [1, 77], "freshMessageCounter": 0
                }
                """,
            contactsJson: """
                {
                    "1": {"id": 1, "displayName": "Me", "address": "me@example.org", "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0},
                    "77": {"id": 77, "displayName": "El Llop", "address": "bot@example.org", "status": "", "isBlocked": false, "isBot": true, "lastSeen": 0}
                }
                """
        )
        let store = ChatStore(client: client, accountId: 910_001, chatId: 401)
        defer { BotProfileIndex.shared.forget(accountId: 910_001) }

        await store.loadNow()

        #expect(store.isOneToOneBotChat)
        #expect(store.botPeer?.id == 77)
        #expect(store.botPeer?.isBot == true)
        #expect(BotProfileIndex.shared.isKnownBotChat(accountId: 910_001, chatId: 401))
    }

    @Test func threeMemberGroupWithBotDoesNotEnableOneToOneBotMode() async {
        let client = BotTopicMockClient(
            chatJson: """
                {
                    "id": 402, "name": "Team", "chatType": "Group",
                    "color": "#3085be", "isMuted": false, "archived": false, "pinned": false,
                    "isContactRequest": false, "canSend": true, "isSelfTalk": false,
                    "isDeviceChat": false, "contactIds": [1, 77, 88], "freshMessageCounter": 0
                }
                """,
            contactsJson: """
                {
                    "1": {"id": 1, "displayName": "Me", "address": "me@example.org", "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0},
                    "77": {"id": 77, "displayName": "El Llop", "address": "bot@example.org", "status": "", "isBlocked": false, "isBot": true, "lastSeen": 0},
                    "88": {"id": 88, "displayName": "Anna", "address": "anna@example.org", "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0}
                }
                """
        )
        let store = ChatStore(client: client, accountId: 910_002, chatId: 402)
        defer { BotProfileIndex.shared.forget(accountId: 910_002) }

        await store.loadNow()

        #expect(!store.isOneToOneBotChat)
        #expect(store.botPeer == nil)
    }

    @Test func assistantTaskAndFormCardsMeasureNonZeroInMacBubble() throws {
        let style = ChatRowStyle()

        let taskSnap = AssistantTaskSnapshot(
            seq: 1,
            state: .running,
            title: "Auditing invoices",
            statusLine: "Checking Q4 receipts",
            phrases: ["Checking Q4 receipts", "Matching bank entries"],
            progress: nil,
            canStop: true,
            steps: nil,
            resultSummary: nil
        )
        let taskLayout = AssistantTaskCardView.measure(
            accountId: 1,
            chatId: 401,
            messageId: 10,
            state: AssistantTaskReducedState(
                snapshot: taskSnap, stopRequested: false, liveSeq: nil,
                liveStatusLine: nil, livePhrases: nil, liveProgress: nil),
            isStopPending: false,
            canSend: true,
            at: .zero,
            maxWidth: 360,
            style: style
        )
        #expect(taskLayout != nil)
        #expect((taskLayout?.rect.height ?? 0) >= 46)

        let formSnap = FormSnapshot(
            seq: 1,
            state: .open,
            title: "YNAB Setup",
            prompt: "Choose your default budget",
            fields: [
                FormField(
                    id: "budget", label: "Budget", hint: nil, required: true, error: nil,
                    kind: .text(multiline: false, maxLength: 80, inputHint: nil, defaultValue: nil))
            ],
            submitLabel: "Save",
            error: nil,
            values: nil,
            expiresAt: nil
        )
        let formLayout = FormCardView.measure(
            accountId: 1,
            messageId: 11,
            state: FormReducedState(snapshot: formSnap, pendingAction: nil),
            canSend: true,
            isOutgoing: false,
            at: .zero,
            maxWidth: 360,
            style: style
        )
        #expect(formLayout != nil)
        #expect((formLayout?.rect.height ?? 0) > 60)

        let htmlLayout = HtmlCardView.measure(
            accountId: 1,
            messageId: 12,
            file: "/tmp/nonexistent.html.xdc",
            aspectRatio: 1.5,
            title: "Summary",
            at: .zero,
            maxWidth: 320,
            style: style
        )
        #expect(htmlLayout.rect.width == 320)
        #expect(htmlLayout.rect.height == HtmlCardModel.reservedHeight(forWidth: 320, aspectRatio: 1.5))
    }

    @Test func partialContactLookupInThreeMemberGroupCannotSpoofBotTopicGroup() async {
        let client = BotTopicMockClient(
            chatJson: """
                {
                    "id": 403, "name": "Partial", "chatType": "Group",
                    "color": "#3085be", "isMuted": false, "archived": false, "pinned": false,
                    "isContactRequest": false, "canSend": true, "isSelfTalk": false,
                    "isDeviceChat": false, "contactIds": [1, 77, 88], "freshMessageCounter": 0
                }
                """,
            // Contact 88 is missing from get_contacts_by_ids response (partial lookup).
            contactsJson: """
                {
                    "1": {"id": 1, "displayName": "Me", "address": "me@example.org", "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0},
                    "77": {"id": 77, "displayName": "El Llop", "address": "bot@example.org", "status": "", "isBlocked": false, "isBot": true, "lastSeen": 0}
                }
                """
        )
        let store = ChatStore(client: client, accountId: 910_003, chatId: 403)
        defer { BotProfileIndex.shared.forget(accountId: 910_003) }

        await store.loadNow()

        #expect(!store.isOneToOneBotChat)
        #expect(store.botPeer == nil)
    }

    @Test func formerHumanSenderInBotTopicGroupIsNotTrustedAsBot() async throws {
        let client = BotTopicMockClient(
            chatJson: """
                {
                    "id": 404, "name": "Comptabilitat", "chatType": "Group",
                    "color": "#3085be", "isMuted": false, "archived": false, "pinned": false,
                    "isContactRequest": false, "canSend": true, "isSelfTalk": false,
                    "isDeviceChat": false, "contactIds": [1, 77], "freshMessageCounter": 0
                }
                """,
            contactsJson: """
                {
                    "1": {"id": 1, "displayName": "Me", "address": "me@example.org", "status": "", "isBlocked": false, "isBot": false, "lastSeen": 0},
                    "77": {"id": 77, "displayName": "El Llop", "address": "bot@example.org", "status": "", "isBlocked": false, "isBot": true, "lastSeen": 0}
                }
                """
        )
        let store = ChatStore(client: client, accountId: 910_004, chatId: 404)
        defer { BotProfileIndex.shared.forget(accountId: 910_004) }

        await store.loadNow()

        let botMsg = try JSONDecoder().decode(
            ChatMessage.self,
            from: Data(
                """
                {"id": 100, "chatId": 404, "fromId": 77, "text": "", "timestamp": 1000, "sortTimestamp": 1000, "receivedTimestamp": 1000,
                 "state": 10, "viewType": "Webxdc", "dimensionsWidth": 0, "dimensionsHeight": 0, "isInfo": false, "systemMessageType": "Unknown",
                 "sender": {"id": 77, "displayName": "El Llop", "address": "bot@example.org", "color": "#3085be"}}
                """.utf8))
        let formerHumanMsg = try JSONDecoder().decode(
            ChatMessage.self,
            from: Data(
                """
                {"id": 101, "chatId": 404, "fromId": 88, "text": "", "timestamp": 900, "sortTimestamp": 900, "receivedTimestamp": 900,
                 "state": 10, "viewType": "Webxdc", "dimensionsWidth": 0, "dimensionsHeight": 0, "isInfo": false, "systemMessageType": "Unknown",
                 "sender": {"id": 88, "displayName": "Anna", "address": "anna@example.org", "color": "#876492"}}
                """.utf8))

        #expect(store.isTrustedBotSender(botMsg))
        #expect(!store.isTrustedBotSender(formerHumanMsg))
    }

    @Test func hugeFormNumberDoesNotTrapDisplayText() {
        let huge = FormValue.number(1e30)
        #expect(!huge.displayText.isEmpty)
        #expect(FormValue.number(42).displayText == "42")
    }
}
