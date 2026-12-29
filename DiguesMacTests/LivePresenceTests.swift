import Chatmail
import Foundation
import Testing

@testable import Digues

@Suite("Human 1:1 Live Status (presence v1)")
struct LivePresenceTests {
    private static func makeAnchorFile(
        dir: URL, name: String = "live-status.presence.xdc", type: String = "presence"
    ) throws -> URL {
        let url = dir.appending(path: name)
        let manifest = Data(#"{"schema":1,"type":"\#(type)","version":1}"#.utf8)
        let zip = try makeMinimalZip(entries: [("native.json", manifest), ("index.html", Data("ok".utf8))])
        try zip.write(to: url)
        return url
    }

    /// Minimal uncompressed (STORE) ZIP writer so tests create verified `.xdc` files on disk without external tools.
    private static func makeMinimalZip(entries: [(String, Data)]) throws -> Data {
        var data = Data()
        var central = Data()
        for (name, body) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(body)
            let localOffset = UInt32(data.count)

            appendU32(&data, 0x0403_4b50)
            appendU16(&data, 20)
            appendU16(&data, 0)
            appendU16(&data, 0)
            appendU16(&data, 0)
            appendU16(&data, 0)
            appendU32(&data, crc)
            appendU32(&data, UInt32(body.count))
            appendU32(&data, UInt32(body.count))
            appendU16(&data, UInt16(nameData.count))
            appendU16(&data, 0)
            data.append(nameData)
            data.append(body)

            appendU32(&central, 0x0201_4b50)
            appendU16(&central, 20)
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, crc)
            appendU32(&central, UInt32(body.count))
            appendU32(&central, UInt32(body.count))
            appendU16(&central, UInt16(nameData.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0)
            appendU32(&central, localOffset)
            central.append(nameData)
        }
        let centralOffset = UInt32(data.count)
        data.append(central)
        appendU32(&data, 0x0605_4b50)
        appendU16(&data, 0)
        appendU16(&data, 0)
        appendU16(&data, UInt16(entries.count))
        appendU16(&data, UInt16(entries.count))
        appendU32(&data, UInt32(central.count))
        appendU32(&data, centralOffset)
        appendU16(&data, 0)
        return data
    }

    private static func appendU16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendU32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return ~crc
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "digues-live-presence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeMessage(
        id: Int, fromId: Int, file: String?, fileName: String? = "live-status.presence.xdc",
        viewType: String = "Webxdc", downloadState: String = "Done", senderAddr: String = "partner@example.org"
    ) throws -> ChatMessage {
        let state = fromId == 1 ? 26 : 10
        let fileField = file.map { #","file":"\#($0)""# } ?? ""
        let fileNameField = fileName.map { #","fileName":"\#($0)""# } ?? ""
        let json = """
            {"kind":"message","id":\(id),"chatId":10,"fromId":\(fromId),"text":"","state":\(state),
             "timestamp":\(id),"sortTimestamp":\(id),"receivedTimestamp":\(id),"downloadState":"\(downloadState)"
             \(fileField)\(fileNameField),
             "sender":{"id":\(fromId),"displayName":"Partner","address":"\(senderAddr)","color":"#5A8DEE"},
             "viewType":"\(viewType)","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
            """
        return try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
    }

    @Test func presenceParserKeepsFromForHumansAndRejectsBotKinds() {
        let data = Data(#"{"v":1,"t":"presence","kind":"typing","ttlMs":6000,"from":"0123456789abcdef"}"#.utf8)
        let parsed = PresenceEvent.parse(data, isBot: false, isGroup: false)
        #expect(parsed?.kind == .typing)
        #expect(parsed?.from == "0123456789abcdef")

        // Bots ignore the human `from` field.
        let botParsed = PresenceEvent.parse(data, isBot: true, isGroup: false)
        #expect(botParsed?.from == nil)

        let botOnly = Data(#"{"v":1,"t":"presence","kind":"thinking","from":"0123456789abcdef"}"#.utf8)
        #expect(PresenceEvent.parse(botOnly, isBot: false, isGroup: false) == nil)
    }

    @Test func chooseAnchorPicksNewestPerSenderThenLowestTagDeterministically() {
        let a = LivePresence.selfTag(address: "alice@example.org")
        let b = LivePresence.selfTag(address: "bob@example.org")
        let lower = min(a, b)
        let higher = max(a, b)

        let candidates1 = [
            LivePresence.AnchorCandidate(messageId: 10, senderTag: higher),
            LivePresence.AnchorCandidate(messageId: 12, senderTag: lower),
            LivePresence.AnchorCandidate(messageId: 20, senderTag: lower),
            LivePresence.AnchorCandidate(messageId: 25, senderTag: higher),
        ]
        let candidates2 = Array(candidates1.reversed())

        #expect(LivePresence.chooseAnchor(candidates: candidates1)?.messageId == 20)
        #expect(LivePresence.chooseAnchor(candidates: candidates2)?.messageId == 20)
    }

    @Test @MainActor func anchorRecreateCooldownEnforces24Hours() {
        let suiteName = "digues.test.livePresence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class TestClock: @unchecked Sendable {
            var now: Date
            init(_ now: Date) { self.now = now }
        }
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let lp = LivePresence(defaults: defaults, now: { clock.now })

        #expect(lp.canSendAnchor(accountId: 1, chatId: 10))
        lp.recordAnchorSent(accountId: 1, chatId: 10)
        #expect(!lp.canSendAnchor(accountId: 1, chatId: 10))

        clock.now = clock.now.addingTimeInterval(23 * 3600)
        #expect(!lp.canSendAnchor(accountId: 1, chatId: 10))

        clock.now = clock.now.addingTimeInterval(3600)
        #expect(lp.canSendAnchor(accountId: 1, chatId: 10))
    }

    @Test @MainActor func isLiveStatusAnchorRequiresVerifiedPresenceArchiveInHumanSingleChat() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let presenceFile = try Self.makeAnchorFile(dir: dir, name: "live-status.presence.xdc", type: "presence")
        let avatarFile = try Self.makeAnchorFile(dir: dir, name: "fake.presence.xdc", type: "bot-avatar")

        let validMsg = try Self.makeMessage(id: 801, fromId: 5, file: presenceFile.path)
        let filenameOnly = try Self.makeMessage(id: 802, fromId: 5, file: nil, fileName: "live-status.presence.xdc")
        let wrongManifest = try Self.makeMessage(id: 803, fromId: 5, file: avatarFile.path, fileName: "fake.presence.xdc")

        let accountId = 9910
        defer { WebxdcNativeStore.shared.forget(accountId: accountId) }
        #expect(
            await WebxdcNativeStore.isLiveStatusAnchor(validMsg, accountId: accountId, isSingle: true, isPeerBot: false))
        #expect(
            !(await WebxdcNativeStore.isLiveStatusAnchor(
                validMsg, accountId: accountId, isSingle: false, isPeerBot: false)))
        #expect(
            !(await WebxdcNativeStore.isLiveStatusAnchor(
                validMsg, accountId: accountId, isSingle: true, isPeerBot: true)))
        #expect(
            !(await WebxdcNativeStore.isLiveStatusAnchor(
                filenameOnly, accountId: accountId, isSingle: true, isPeerBot: false)))
        #expect(
            !(await WebxdcNativeStore.isLiveStatusAnchor(
                wrongManifest, accountId: accountId, isSingle: true, isPeerBot: false)))
    }

    @Test @MainActor func historyItemBuildMapsLiveStatusAnchorToServiceRow() throws {
        let incoming = try Self.makeMessage(id: 50, fromId: 5, file: nil)
        let outgoing = try Self.makeMessage(id: 51, fromId: 1, file: nil)

        let items = HistoryItem.build(
            [incoming, outgoing], isGroup: false, liveStatusAnchorIds: [50, 51], liveStatusPeerName: "Anna")
        let services = items.compactMap { item -> (Int, String, String?)? in
            if case .service(let id, let text, let icon) = item { return (id, text, icon) }
            return nil
        }
        #expect(services.count == 2)
        #expect(services[0].0 == 50)
        #expect(services[0].1 == LivePresence.serviceText(isOutgoing: false, peerName: "Anna"))
        #expect(services[0].2 == "dot.radiowaves.left.and.right")
        #expect(services[1].0 == 51)
        #expect(services[1].1 == LivePresence.serviceText(isOutgoing: true, peerName: "Anna"))
    }

    @Test @MainActor func presenceStoreDropsSelfTagAndAppliesPeerFrames() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.presenceStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9911
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")

        let myTag = LivePresence.selfTag(address: "me@example.org")
        let peerTag = LivePresence.selfTag(address: "partner@example.org")
        let sidOtherDevice = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let sidPeer = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        // Frame from own Mac/iPad (same account tag) must be dropped.
        let ownBody = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6000, from: myTag))
        let ownFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidOtherDevice, seq: 0, body: ownBody))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: ownFrame))
        #expect(store.active(accountId: accountId, chatId: 10) == nil)

        // Frame missing `from` must be dropped in human chat.
        let missingFrom = Data(#"{"v":1,"t":"presence","kind":"typing","ttlMs":6000}"#.utf8)
        let missingFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 0, body: missingFrom))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: missingFrame))
        #expect(store.active(accountId: accountId, chatId: 10) == nil)

        // Frame from partner's tag is applied.
        let peerBody = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6000, from: peerTag))
        let peerFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 1, body: peerBody))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: peerFrame))
        #expect(store.active(accountId: accountId, chatId: 10)?.kind == .typing)
    }

    @Test @MainActor func consentAndEphemeralTimerBlockJoining() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9912
        let lp = LivePresence(defaults: defaults)
        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        // Switch is off: peer anchor must NOT trigger advertisement or join.
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(!core.rpcLog.contains("send_webxdc_realtime_advertisement"))

        // Switch is on, but ephemeral timer > 0: must NOT advertise or join.
        lp.setEnabled(true, accountId: accountId, chatId: 10)
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 3600)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(!core.rpcLog.contains("send_webxdc_realtime_advertisement"))
    }

    @Test @MainActor func typingThrottleAndLeaveSerialOrdering() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.order.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class TestClock: @unchecked Sendable {
            var now: Date
            init(_ now: Date) { self.now = now }
        }
        let accountId = 9913
        let clock = TestClock(Date(timeIntervalSince1970: 2_000_000))
        let lp = LivePresence(defaults: defaults, now: { clock.now })
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, now: { clock.now }, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")

        // Rapid keystrokes within 4s send only one realtime frame.
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        clock.now = clock.now.addingTimeInterval(1)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        clock.now = clock.now.addingTimeInterval(2)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.sentRealtimePayloads.count == 1)

        // Leaving sends idle first, then leave_webxdc_realtime, and subsequent publishes are ignored.
        store.leave(accountId: accountId, chatId: 10)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)

        let tail = Array(core.rpcLog.suffix(2))
        #expect(tail == ["send_webxdc_realtime_data", "leave_webxdc_realtime"])
        let lastFrame = try #require(core.sentRealtimePayloads.last.flatMap(WebxdcRealtimeFrame.decodeControl))
        let lastEvent = try #require(PresenceEvent.parse(lastFrame.body, isBot: false, isGroup: false))
        #expect(lastEvent.kind == .idle)
    }

    @Test @MainActor func clearHistoryRetainsWinningHumanAnchorAndSilencesNotification() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let accountId = 9914
        defer { WebxdcNativeStore.shared.forget(accountId: accountId) }
        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let plan = try await WebxdcNativeStore.clearHistoryPlan(client: core, accountId: accountId, chatId: 10)
        #expect(plan.retainedSilentAnchors)
        #expect(plan.deleteIds == [1])

        let chat = try await core.getBasicChatInfo(accountId: accountId, chatId: 10)
        let notifiesAnchor = try await MessageNotification.notifies(chat, accountId: accountId, msgId: 2, client: core)
        let notifiesText = try await MessageNotification.notifies(chat, accountId: accountId, msgId: 1, client: core)
        #expect(!notifiesAnchor)
        #expect(notifiesText)
    }

    private static func realtimeDataEvent(accountId: Int, msgId: Int, data: Data) throws -> CoreEvent {
        let bytes = data.map(String.init).joined(separator: ",")
        let json = """
            {"contextId":\(accountId),"event":{"kind":"WebxdcRealtimeData","msgId":\(msgId),"data":[\(bytes)]}}
            """
        return try JSONDecoder().decode(CoreEvent.self, from: Data(json.utf8))
    }
}

private final class LivePresenceTestCore: CoreClient, @unchecked Sendable {
    let anchorPath: String
    let ephemeralTimer: Int
    private let lock = NSLock()
    private var _rpcLog: [String] = []
    private var _sentRealtimePayloads: [Data] = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    var rpcLog: [String] { lock.withLock { _rpcLog } }
    var sentRealtimePayloads: [Data] { lock.withLock { _sentRealtimePayloads } }

    init(anchorPath: String, ephemeralTimer: Int) {
        self.anchorPath = anchorPath
        self.ephemeralTimer = ephemeralTimer
    }

    func waitForMethod(_ method: String) async throws {
        let alreadySeen = lock.withLock { _rpcLog.contains(method) }
        if alreadySeen { return }
        await withCheckedContinuation { cont in
            lock.withLock {
                if _rpcLog.contains(method) {
                    cont.resume()
                } else {
                    waiters[method, default: []].append(cont)
                }
            }
        }
    }

    private func record(_ method: String, payload: Data? = nil) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            _rpcLog.append(method)
            if let payload { _sentRealtimePayloads.append(payload) }
            return waiters.removeValue(forKey: method) ?? []
        }
        for cont in toResume { cont.resume() }
    }

    func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        if method == "send_webxdc_realtime_data", let bytes = params[2] as? [UInt8] {
            record(method, payload: Data(bytes))
        } else {
            record(method)
        }
        let json: String
        switch method {
        case "get_config":
            json = "\"me@example.org\""
        case "get_basic_chat_info":
            json = """
                {"id":10,"name":"Partner","color":"#5A8DEE","chatType":"Single","isEncrypted":true,
                 "isContactRequest":false,"isDeviceChat":false,"isSelfTalk":false,"isMuted":false,
                 "archived":false,"pinned":false,"canSend":true}
                """
        case "get_chat_contacts":
            json = "[1,5]"
        case "get_contact":
            let id = params[1] as? Int ?? 5
            let addr = id == 1 ? "me@example.org" : "partner@example.org"
            json = """
                {"id":\(id),"displayName":"Partner","address":"\(addr)","color":"#5A8DEE",
                 "status":"","isBlocked":false,"isBot":false,"lastSeen":0}
                """
        case "get_chat_ephemeral_timer":
            json = "\(ephemeralTimer)"
        case "get_chat_media":
            let viewType = params[2] as? String
            json = viewType == "Webxdc" ? "[2]" : "[]"
        case "get_message_ids":
            json = "[1,2]"
        case "get_message":
            let id = params[1] as? Int ?? 1
            json = messageJSON(id: id)
        case "get_messages":
            let requested = params[1] as? [Int] ?? []
            let entries = requested.map { "\"\($0)\":\(messageJSON(id: $0))" }.joined(separator: ",")
            json = "{\(entries)}"
        default:
            json = "null"
        }
        return try JSONDecoder().decode(R.self, from: Data(json.utf8))
    }

    private func messageJSON(id: Int) -> String {
        if id == 2 {
            return """
                {"kind":"message","id":2,"chatId":10,"fromId":5,"text":"","state":10,
                 "timestamp":2,"sortTimestamp":2,"receivedTimestamp":2,"downloadState":"Done",
                 "file":"\(anchorPath)","fileName":"live-status.presence.xdc",
                 "sender":{"id":5,"displayName":"Partner","address":"partner@example.org","color":"#5A8DEE"},
                 "viewType":"Webxdc","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
                """
        }
        return """
            {"kind":"message","id":1,"chatId":10,"fromId":5,"text":"Hello","state":10,
             "timestamp":1,"sortTimestamp":1,"receivedTimestamp":1,"downloadState":"Done",
             "sender":{"id":5,"displayName":"Partner","address":"partner@example.org","color":"#5A8DEE"},
             "viewType":"Text","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
            """
    }
}
