import Chatmail
import CryptoKit
import Foundation
import Testing

@testable import Digues

@Suite("Pending native WebXDC interactive cards")
struct WebxdcNativePendingTests {
    enum CardKind: String, CaseIterable, Sendable {
        case ask
        case secret
        case form
        case task

        var fileName: String {
            switch self {
            case .ask: "req.ask.xdc"
            case .secret: "req.secret.xdc"
            case .form: "req.form.xdc"
            case .task: "req.task.xdc"
            }
        }

        var manifestType: String {
            switch self {
            case .ask: "ask"
            case .secret: "secret"
            case .form: "form"
            case .task: "assistant-task"
            }
        }

        var openingUpdateJSON: String {
            switch self {
            case .ask:
                return
                    #"[{"payload":{"v":1,"seq":1,"state":"open","prompt":"Confirm?","options":[{"id":"yes","label":"Yes"}]}}]"#
            case .secret:
                let pk = SecretCrypto.base64URLEncode(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
                return
                    #"[{"payload":{"v":1,"seq":1,"state":"open","title":"API Key","prompt":"Enter key","retention":"ephemeral","handoff_pk":"\#(pk)","fields":[{"id":"k","label":"Key","kind":"secret"}],"expiresAt":4102444800}}]"#
            case .form:
                return
                    #"[{"payload":{"v":1,"seq":1,"state":"open","title":"Details","fields":[{"id":"name","kind":"text","label":"Name"}]}}]"#
            case .task:
                return
                    #"[{"payload":{"v":1,"seq":1,"state":"running","title":"Working","statusLine":"Running","canStop":true}}]"#
            }
        }
    }

    private final class StubCardCore: CoreClient, @unchecked Sendable {
        var updatesJSON = "[]"

        func request<T: Decodable & Sendable>(
            _ method: String, _ params: [any Encodable & Sendable], as type: T.Type
        ) async throws -> T {
            if method == "get_webxdc_status_updates" {
                let data = try JSONEncoder().encode(updatesJSON)
                return try JSONDecoder().decode(T.self, from: data)
            }
            if method == "send_webxdc_realtime_advertisement" {
                return try JSONDecoder().decode(T.self, from: Data("null".utf8))
            }
            throw NSError(domain: "StubCardCore", code: 1)
        }
    }

    private static func makeMinimalXdcZip(nativeType: String, in dir: URL) throws -> String {
        let manifest = Data(#"{"schema":1,"type":"\#(nativeType)","version":1}"#.utf8)
        let name = Data("native.json".utf8)
        var zip = Data()
        func append16(_ v: UInt16) {
            var le = v.littleEndian
            zip.append(Data(bytes: &le, count: 2))
        }
        func append32(_ v: UInt32) {
            var le = v.littleEndian
            zip.append(Data(bytes: &le, count: 4))
        }
        let crc: UInt32 = 0
        // Local file header
        append32(0x0403_4b50)
        append16(20)
        append16(0)
        append16(0)
        append16(0)
        append16(0)
        append32(crc)
        append32(UInt32(manifest.count))
        append32(UInt32(manifest.count))
        append16(UInt16(name.count))
        append16(0)
        zip.append(name)
        zip.append(manifest)

        let centralStart = UInt32(zip.count)
        // Central directory file header
        append32(0x0201_4b50)
        append16(20)
        append16(20)
        append16(0)
        append16(0)
        append16(0)
        append16(0)
        append32(crc)
        append32(UInt32(manifest.count))
        append32(UInt32(manifest.count))
        append16(UInt16(name.count))
        append16(0)
        append16(0)
        append16(0)
        append16(0)
        append32(0)
        append32(0)
        zip.append(name)

        let centralSize = UInt32(zip.count) - centralStart
        // End of central directory
        append32(0x0605_4b50)
        append16(0)
        append16(0)
        append16(1)
        append16(1)
        append32(centralSize)
        append32(centralStart)
        append16(0)

        let url = dir.appending(path: "\(nativeType)-\(UUID().uuidString).xdc")
        try zip.write(to: url)
        return url.path
    }

    private static func makeWebxdcMessage(
        id: Int,
        fileName: String,
        file: String?,
        receivedTimestamp: Int64,
        downloadState: String = "Done",
        fromId: Int = 20
    ) throws -> ChatMessage {
        var json: [String: Any] = [
            "id": id,
            "chatId": 10,
            "fromId": fromId,
            "text": "",
            "timestamp": receivedTimestamp,
            "sortTimestamp": receivedTimestamp,
            "receivedTimestamp": receivedTimestamp,
            "state": fromId == 1 ? 26 : 10,
            "downloadState": downloadState,
            "fileName": fileName,
            "sender": [
                "id": fromId,
                "displayName": "Bot",
                "address": "bot@example.org",
                "color": "#5A8DEE",
            ],
            "viewType": "Webxdc",
            "dimensionsWidth": 0,
            "dimensionsHeight": 0,
            "isInfo": false,
            "systemMessageType": "Unknown",
        ]
        if let file { json["file"] = file }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(ChatMessage.self, from: data)
    }

    @MainActor
    private static func loadCardStore(_ kind: CardKind, accountId: Int, messageId: Int, client: any CoreClient) async {
        switch kind {
        case .ask:
            await AskStore.shared.load(accountId: accountId, messageId: messageId, client: client)
        case .secret:
            await SecretStore.shared.load(accountId: accountId, messageId: messageId, client: client)
        case .form:
            await FormStore.shared.load(accountId: accountId, messageId: messageId, client: client)
        case .task:
            await AssistantTaskStore.shared.load(accountId: accountId, chatId: 10, messageId: messageId, client: client)
        }
    }

    @MainActor
    private static func forgetStores(accountId: Int) {
        WebxdcNativeStore.shared.forget(accountId: accountId)
        AskStore.shared.forget(accountId: accountId)
        SecretStore.shared.forget(accountId: accountId)
        FormStore.shared.forget(accountId: accountId)
        AssistantTaskStore.shared.forget(accountId: accountId)
    }

    @MainActor
    @Test(arguments: CardKind.allCases)
    func freshCardStaysHiddenAfterEmptyFirstLoadUntilSnapshotOrGraceExpiry(kind: CardKind) async throws {
        let accountId = 98_400 + (CardKind.allCases.firstIndex(of: kind) ?? 0)
        let messageId = 5_001
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "digues-pending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            Self.forgetStores(accountId: accountId)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let xdcPath = try Self.makeMinimalXdcZip(nativeType: kind.manifestType, in: tempDir)
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        let freshMsg = try Self.makeWebxdcMessage(
            id: messageId, fileName: kind.fileName, file: xdcPath,
            receivedTimestamp: Int64(baseNow.timeIntervalSince1970))

        // Resolve manifest and perform an empty first status-updates load (simulating seq: 1 arriving in a second email).
        let resolved = await WebxdcNativeStore.shared.load(accountId: accountId, messageId: messageId, file: xdcPath)
        #expect(resolved != nil)

        let core = StubCardCore()
        core.updatesJSON = "[]"
        await Self.loadCardStore(kind, accountId: accountId, messageId: messageId, client: core)

        // Within the grace window, the card stays hidden instead of flashing the generic .xdc bubble.
        #expect(
            ChatStore.isPendingNativeInteractiveCard(
                freshMsg, accountId: accountId, isSingle: true, isPeerBot: true,
                now: baseNow.addingTimeInterval(1), graceExpired: false))

        // Once the grace deadline expires (or on cold open of an old broken card), it falls back to the generic bubble.
        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                freshMsg, accountId: accountId, isSingle: true, isPeerBot: true,
                now: baseNow.addingTimeInterval(1), graceExpired: true))
        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                freshMsg, accountId: accountId, isSingle: true, isPeerBot: true,
                now: baseNow.addingTimeInterval(ChatStore.pendingNativeCardGraceSeconds + 1), graceExpired: false))

        // As soon as seq: 1 arrives, it releases immediately even inside the grace window.
        core.updatesJSON = kind.openingUpdateJSON
        await Self.loadCardStore(kind, accountId: accountId, messageId: messageId, client: core)
        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                freshMsg, accountId: accountId, isSingle: true, isPeerBot: true,
                now: baseNow.addingTimeInterval(1), graceExpired: false))
    }

    @MainActor
    @Test(arguments: CardKind.allCases)
    func downloadingCardWithoutFileStaysHiddenAndExclusionsHold(kind: CardKind) throws {
        let accountId = 98_500 + (CardKind.allCases.firstIndex(of: kind) ?? 0)
        defer { Self.forgetStores(accountId: accountId) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let downloading = try Self.makeWebxdcMessage(
            id: 6_001, fileName: kind.fileName, file: nil,
            receivedTimestamp: Int64(now.timeIntervalSince1970), downloadState: "InProgress")
        #expect(
            ChatStore.isPendingNativeInteractiveCard(
                downloading, accountId: accountId, isSingle: true, isPeerBot: true, now: now))

        // Failed downloads, outgoing messages, and non-bot chats are never hidden.
        let failed = try Self.makeWebxdcMessage(
            id: 6_002, fileName: kind.fileName, file: nil,
            receivedTimestamp: Int64(now.timeIntervalSince1970), downloadState: "Failure")
        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                failed, accountId: accountId, isSingle: true, isPeerBot: true, now: now))

        let outgoing = try Self.makeWebxdcMessage(
            id: 6_003, fileName: kind.fileName, file: nil,
            receivedTimestamp: Int64(now.timeIntervalSince1970), downloadState: "InProgress", fromId: 1)
        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                outgoing, accountId: accountId, isSingle: true, isPeerBot: true, now: now))

        #expect(
            !ChatStore.isPendingNativeInteractiveCard(
                downloading, accountId: accountId, isSingle: true, isPeerBot: false, now: now))
    }
}
