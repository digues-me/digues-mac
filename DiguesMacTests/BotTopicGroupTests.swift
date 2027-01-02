import AppKit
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

    @Test func assistantTaskAndFormCardsAlignWithGroupBubbleOriginAndRenderCleanly() async throws {
        let accountId = 910_099
        let chatId = 409
        defer {
            WebxdcNativeStore.shared.forget(accountId: accountId)
            AssistantTaskStore.shared.forget(accountId: accountId)
            FormStore.shared.forget(accountId: accountId)
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "bot-card-visual-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeArchive(_ type: String) throws -> String {
            let manifest = Data(#"{"schema":1,"type":"\#(type)","version":1}"#.utf8)
            let name = Data("native.json".utf8)
            var zip = Data()
            func a16(_ v: UInt16) { zip.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8)]) }
            func a32(_ v: UInt32) {
                zip.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)])
            }
            a32(0x0403_4b50); a16(20); a16(0); a16(0); a16(0); a16(0); a32(0)
            a32(UInt32(manifest.count)); a32(UInt32(manifest.count)); a16(UInt16(name.count)); a16(0)
            zip.append(name); zip.append(manifest)
            let centralStart = UInt32(zip.count)
            a32(0x0201_4b50); a16(20); a16(20); a16(0); a16(0); a16(0); a16(0); a32(0)
            a32(UInt32(manifest.count)); a32(UInt32(manifest.count)); a16(UInt16(name.count)); a16(0); a16(0)
            a16(0); a16(0); a32(0); a32(0); zip.append(name)
            let centralSize = UInt32(zip.count) - centralStart
            a32(0x0605_4b50); a16(0); a16(0); a16(1); a16(1); a32(centralSize); a32(centralStart); a16(0)
            let url = dir.appending(path: "\(type).xdc")
            try zip.write(to: url)
            return url.path
        }

        let taskFile = try makeArchive("assistant-task")
        let formFile = try makeArchive("form")
        _ = await WebxdcNativeStore.shared.load(accountId: accountId, messageId: 501, file: taskFile)
        _ = await WebxdcNativeStore.shared.load(accountId: accountId, messageId: 502, file: formFile)

        final class CardUpdateClient: CoreClient, Sendable {
            func request<R: Decodable & Sendable>(
                _ method: String, _ params: [any Encodable & Sendable], as: R.Type
            ) async throws -> R {
                if method == "get_webxdc_status_updates", let msgId = params[1] as? Int {
                    let updates: String
                    if msgId == 501 {
                        updates =
                            #"[{"serial":1,"payload":{"v":1,"seq":1,"state":"running","title":"Primera prova YNAB (només lectura)","statusLine":"un segon que t'ho miro amb calma","canStop":true}}]"#
                    } else {
                        updates =
                            #"[{"serial":1,"payload":{"v":1,"seq":1,"state":"open","title":"Configuració YNAB","prompt":"Tria el pressupost per defecte","submitLabel":"Omplir","fields":[{"id":"budget","kind":"text","label":"Pressupost","required":true}]}}]"#
                    }
                    return try JSONDecoder().decode(R.self, from: JSONEncoder().encode(updates))
                }
                return try await MockRPCClient().request(method, params, as: R.self)
            }
        }
        let cardClient = CardUpdateClient()
        await AssistantTaskStore.shared.load(accountId: accountId, chatId: chatId, messageId: 501, client: cardClient)
        await FormStore.shared.load(accountId: accountId, messageId: 502, client: cardClient)

        let darkStyle = ChatRowStyle(isDark: true)
        let taskMsg = try ChatHistoryFixture.message(
            501, text: "", from: 77,
            fields: ["chatId": chatId, "viewType": "Webxdc", "file": taskFile, "fileName": "a.task.xdc", "downloadState": "Done"])
        let formMsg = try ChatHistoryFixture.message(
            502, text: "", from: 77,
            fields: ["chatId": chatId, "viewType": "Webxdc", "file": formFile, "fileName": "a.form.xdc", "downloadState": "Done"])

        let paneWidth: CGFloat = 600
        let textWidth = ChatRowLayout.textWidth(pane: paneWidth, group: true)

        var taskOptions = ChatRowOptions()
        taskOptions.webxdc = WebxdcBubble(
            accountId: accountId, messageId: 501, isOutgoing: false, isOneToOneChat: true, isPeerBot: true)
        let taskItem = HistoryItem.message(
            taskMsg, position: .standalone, showsName: false, showsAvatar: true, groupColumn: true, key: 501)
        let taskRow = ChatRowLayout(entry: .item(taskItem), width: textWidth, style: darkStyle, options: taskOptions)
        #expect(taskRow.fill == nil)
        #expect(taskRow.assistantTaskCard != nil)

        var formOptions = ChatRowOptions()
        formOptions.webxdc = WebxdcBubble(
            accountId: accountId, messageId: 502, isOutgoing: false, isOneToOneChat: true, isPeerBot: true)
        let formItem = HistoryItem.message(
            formMsg, position: .standalone, showsName: false, showsAvatar: true, groupColumn: true, key: 502)
        let formRow = ChatRowLayout(entry: .item(formItem), width: textWidth, style: darkStyle, options: formOptions)
        #expect(formRow.formCard != nil)

        let canvas = FlippedView(frame: CGRect(x: 0, y: 0, width: paneWidth, height: taskRow.height + formRow.height + 24))
        canvas.wantsLayer = true
        canvas.appearance = NSAppearance(named: .darkAqua)
        canvas.layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1).cgColor

        let taskRowView = ChatRowView(frame: CGRect(x: 0, y: 8, width: paneWidth, height: taskRow.height))
        taskRowView.appearance = canvas.appearance
        taskRowView.show(taskRow)
        taskRowView.layoutSubtreeIfNeeded()
        canvas.addSubview(taskRowView)

        let formRowView = ChatRowView(
            frame: CGRect(x: 0, y: taskRowView.frame.maxY + 8, width: paneWidth, height: formRow.height))
        formRowView.appearance = canvas.appearance
        formRowView.show(formRow)
        formRowView.layoutSubtreeIfNeeded()
        canvas.addSubview(formRowView)

        let taskOrigin = taskRow.origin(in: paneWidth)
        let taskSubview = try #require(taskRowView.subviews.first { $0 is AssistantTaskCardView })
        #expect(taskSubview.frame.minX >= taskOrigin.x)

        let formOrigin = formRow.origin(in: paneWidth)
        let formSubview = try #require(formRowView.subviews.first { $0 is FormCardView })
        #expect(formSubview.frame.minX >= formOrigin.x)

        if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
            canvas.cacheDisplay(in: canvas.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? FileManager.default.createDirectory(
                    atPath: "/tmp/digues-mac-webxdc-parity", withIntermediateDirectories: true)
                try? png.write(to: URL(fileURLWithPath: "/tmp/digues-mac-webxdc-parity/cards-dark.png"))
            }
        }
    }

    @Test func subbotIndexMarksRevokesAndHidesGroupSenderInChatListCell() throws {
        let accountId = 910_055
        let chatId = 555
        defer { BotProfileIndex.shared.forget(accountId: accountId) }

        BotProfileIndex.shared.markSubbotChat(accountId: accountId, chatId: chatId)
        #expect(BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: chatId))

        let json = """
            {"id": 555, "name": "Cabreta Comptable", "chatType": "Group", "color": "#3085be",
             "isGroup": true, "isMuted": false, "isArchived": false, "isPinned": false, "isSelfTalk": false,
             "isDeviceTalk": false, "isContactRequest": false, "freshMessageCounter": 0,
             "summaryText1": "El Llop", "summaryText2": "no s'ha escrit res a ynab", "summaryStatus": 10}
            """
        let item = try JSONDecoder().decode(ChatListItem.self, from: Data(json.utf8))
        let cell = ChatListCellView()
        cell.configure(item, accountId: accountId)
        let senderField = cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "El Llop" }
        #expect(senderField == nil)

        BotProfileIndex.shared.revokeSubbotChat(accountId: accountId, chatId: chatId)
        #expect(!BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: chatId))
        #expect(BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: chatId))
        // Revocation is irreversible.
        BotProfileIndex.shared.markSubbotChat(accountId: accountId, chatId: chatId)
        #expect(!BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: chatId))
    }

    @Test func botConfigSnapshotParsesExplicitSubbotFlag() throws {
        let snap = try #require(
            BotConfigReducer.parseSnapshot([
                "v": 1, "seq": 1, "state": "open", "title": "Cabreta Comptable",
                "subbot": true, "documents": [], "routines": [], "settings": [],
            ]))
        #expect(snap.isSubbot)

        let defaultSnap = try #require(
            BotConfigReducer.parseSnapshot([
                "v": 1, "seq": 1, "state": "open", "title": "Main Bot",
                "documents": [], "routines": [], "settings": [],
            ]))
        #expect(!defaultSnap.isSubbot)
    }
}
