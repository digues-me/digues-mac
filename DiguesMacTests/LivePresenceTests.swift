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

    @Test(arguments: [
        (
            #"{"v":1,"t":"presence","kind":"uploading_audio","fallback":"uploading","from":"0123456789abcdef"}"#, false,
            PresenceKind.uploading
        ),
        (#"{"v":1,"t":"presence","kind":"future_clear","fallback":"idle","from":"0123456789abcdef"}"#, false, PresenceKind.idle),
        (#"{"v":1,"t":"presence","kind":"planning","fallback":"thinking","label":"Planning…"}"#, true, PresenceKind.thinking),
        (#"{"v":1,"t":"presence","kind":"thinking","fallback":"typing","from":"0123456789abcdef"}"#, false, nil),
        (#"{"v":1,"t":"presence","kind":"future_bot_state","fallback":"thinking","from":"0123456789abcdef"}"#, false, nil),
        (#"{"v":1,"t":"presence","kind":"future_unknown","fallback":"also_unknown","from":"0123456789abcdef"}"#, false, nil),
        (#"{"v":1,"t":"presence","kind":"future_unknown","from":"0123456789abcdef"}"#, false, nil),
        (#"{"v":1,"t":"presence","kind":"typing","fallback":123,"from":"0123456789abcdef"}"#, false, PresenceKind.typing),
    ])
    func fallbackResolutionEnforcesKnownBaselineAndBotOnlyRule(
        json: String, isBot: Bool, expected: PresenceKind?
    ) {
        let parsed = PresenceEvent.parse(Data(json.utf8), isBot: isBot, isGroup: false)
        #expect(parsed?.kind == expected)
    }

    @Test(arguments: [
        (PresenceKind.choosingSticker, ChatActivityIndicatorKind.choosing),
        (PresenceKind.choosingGif, ChatActivityIndicatorKind.choosing),
        (PresenceKind.uploadingPhoto, ChatActivityIndicatorKind.uploading),
        (PresenceKind.uploadingVideo, ChatActivityIndicatorKind.uploading),
        (PresenceKind.uploadingFile, ChatActivityIndicatorKind.uploading),
    ])
    func newHumanPresenceKindsParseEncodeAndMapToIndicators(
        kind: PresenceKind, expectedIndicator: ChatActivityIndicatorKind
    ) throws {
        #expect(!kind.isBotOnly)
        #expect(kind.localizedFallbackLabel != nil)
        #expect(ChatActivityIndicatorKind(presenceKind: kind) == expectedIndicator)

        let encoded = try #require(LivePresence.encodePayload(kind: kind, ttlMs: 6000, from: "0123456789abcdef"))
        let parsed = try #require(PresenceEvent.parse(encoded, isBot: false, isGroup: false))
        #expect(parsed.kind == kind)
        #expect(parsed.from == "0123456789abcdef")
    }

    @Test(arguments: [
        (["Image"], PresenceKind.uploadingPhoto),
        (["Image", "Gif"], PresenceKind.uploadingPhoto),
        (["Video"], PresenceKind.uploadingVideo),
        (["File"], PresenceKind.uploadingFile),
        (["Audio"], PresenceKind.uploadingFile),
        (["Image", "Video"], PresenceKind.uploading),
        (["Sticker"], nil),
        (["Voice"], nil),
        ([], nil),
    ])
    func uploadingKindMatchesAttachmentBatch(viewtypes: [String], expected: PresenceKind?) {
        #expect(PresenceKind.uploadingKind(for: viewtypes) == expected)
    }

    @Test(arguments: [
        PresenceKind.choosingSticker,
        .choosingGif,
        .uploadingPhoto,
        .uploadingVideo,
        .uploadingFile,
    ])
    @MainActor func publishSendsAllNewHumanPresenceKinds(kind: PresenceKind) async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.publish.\(kind.rawValue).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9921
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")
        await store.drainOperations(accountId: accountId, chatId: 10)

        store.publish(kind: kind, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)

        let decodedKinds = core.sentRealtimePayloads.compactMap { raw -> PresenceKind? in
            guard let frame = WebxdcRealtimeFrame.decodeControl(raw),
                let ev = PresenceEvent.parse(frame.body, isBot: false, isGroup: false)
            else { return nil }
            return ev.kind
        }
        #expect(decodedKinds.contains(kind))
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
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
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
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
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
        let store = PresenceStore(livePresence: lp, defaults: defaults, now: { clock.now }, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")
        await store.drainOperations(accountId: accountId, chatId: 10)
        let baselinePayloads = core.sentRealtimePayloads.count

        // Rapid keystrokes within 4s send only one realtime frame.
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        clock.now = clock.now.addingTimeInterval(1)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        clock.now = clock.now.addingTimeInterval(2)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.sentRealtimePayloads.count - baselinePayloads == 1)

        // Leaving sends idle + away first, then leave_webxdc_realtime, and subsequent publishes are ignored.
        store.leave(accountId: accountId, chatId: 10)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)

        let tail = Array(core.rpcLog.suffix(3))
        #expect(tail == ["send_webxdc_realtime_data", "send_webxdc_realtime_data", "leave_webxdc_realtime"])
        let lastTwo = Array(core.sentRealtimePayloads.suffix(2))
        let idleFrame = try #require(WebxdcRealtimeFrame.decodeControl(lastTwo[0]))
        let idleEvent = try #require(PresenceEvent.parse(idleFrame.body, isBot: false, isGroup: false))
        #expect(idleEvent.kind == .idle)
        let awayFrame = try #require(WebxdcRealtimeFrame.decodeControl(lastTwo[1]))
        let awayEvent = try #require(LivePresence.OnlineHeartbeat.parse(awayFrame.body))
        #expect(!awayEvent.isActive)
    }

    @Test @MainActor func onlineHeartbeatStaysIndependentOfTypingAndIdle() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.online.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9915
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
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
        let sidPeer = "cccccccccccccccccccccccccccccccc"

        // Own-device online heartbeat is ignored.
        let ownOnline = try #require(LivePresence.encodeOnlinePayload(isActive: true, from: myTag))
        let ownFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 0, body: ownOnline))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: ownFrame))
        #expect(!store.isOnline(accountId: accountId, chatId: 10))

        // Peer online heartbeat sets isOnline without touching activeByChat.
        let peerOnline = try #require(LivePresence.encodeOnlinePayload(isActive: true, from: peerTag))
        let onlineFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 1, body: peerOnline))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: onlineFrame))
        #expect(store.isOnline(accountId: accountId, chatId: 10))
        #expect(store.active(accountId: accountId, chatId: 10) == nil)

        // Peer typing + idle must NOT clear isOnline, and another online heartbeat must NOT clear typing.
        let typingBody = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6000, from: peerTag))
        let typingFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 2, body: typingBody))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: typingFrame))
        #expect(store.active(accountId: accountId, chatId: 10)?.kind == .typing)

        let onlineFrame2 = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 3, body: peerOnline))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: onlineFrame2))
        #expect(store.active(accountId: accountId, chatId: 10)?.kind == .typing)

        let idleBody = try #require(LivePresence.encodePayload(kind: .idle, ttlMs: nil, from: peerTag))
        let idleFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 4, body: idleBody))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: idleFrame))
        #expect(store.active(accountId: accountId, chatId: 10) == nil)
        #expect(store.isOnline(accountId: accountId, chatId: 10))

        // Peer away clears isOnline immediately.
        let awayBody = try #require(LivePresence.encodeOnlinePayload(isActive: false, from: peerTag))
        let awayFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPeer, seq: 5, body: awayBody))
        store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: awayFrame))
        #expect(!store.isOnline(accountId: accountId, chatId: 10))
    }

    @Test @MainActor func suspendAllFollowedBySyncHumanChatRejoinsAndPublishesOnline() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.suspendRejoin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9916
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")
        await store.drainOperations(accountId: accountId, chatId: 10)
        let adsBeforeSuspend = core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count

        // Backgrounding leaves the channel.
        await store.suspendAllAndWait()
        #expect(core.rpcLog.last == "leave_webxdc_realtime")
        let dataBeforeRejoin = core.rpcLog.filter { $0 == "send_webxdc_realtime_data" }.count

        // Returning to foreground re-syncs and must force-advertise + send online heartbeat again.
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement", count: adsBeforeSuspend + 1)
        try await core.waitForMethod("send_webxdc_realtime_data", count: dataBeforeRejoin + 1)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count == adsBeforeSuspend + 1)
        let lastFrame = try #require(core.sentRealtimePayloads.last.flatMap(WebxdcRealtimeFrame.decodeControl))
        let online = try #require(LivePresence.OnlineHeartbeat.parse(lastFrame.body))
        #expect(online.isActive)

        // Subsequent sync while already joined on the same anchor must NOT re-advertise.
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count == adsBeforeSuspend + 1)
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

    @Test @MainActor func backgroundSuspendsHumanPresenceEvenWhenIOStaysUp() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.bg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9920
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")
        await store.drainOperations(accountId: accountId, chatId: 10)

        // Going to background suspends human presence immediately even if core IO stays running,
        // and suspendAllAndWait() still awaits those queued away/leave ops before stop_io.
        store.setAppForeground(false)
        await store.suspendAllAndWait()
        #expect(core.rpcLog.contains("leave_webxdc_realtime"))

        let adsBefore = core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count
        let payloadsBefore = core.sentRealtimePayloads.count
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count == adsBefore)
        #expect(core.sentRealtimePayloads.count == payloadsBefore)

        // Returning to foreground re-advertises and resumes.
        store.setAppForeground(true)
        try await core.waitForMethod("send_webxdc_realtime_advertisement", count: adsBefore + 1)
    }

    @Test @MainActor func restoreAnchorSentRevertsCooldownAfterFailure() {
        let suiteName = "digues.test.cooldown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lp = LivePresence(defaults: defaults)
        #expect(lp.canSendAnchor(accountId: 1, chatId: 10))
        let previous = lp.anchorSentDate(accountId: 1, chatId: 10)
        lp.recordAnchorSent(accountId: 1, chatId: 10)
        #expect(!lp.canSendAnchor(accountId: 1, chatId: 10))
        lp.restoreAnchorSent(previous, accountId: 1, chatId: 10)
        #expect(lp.canSendAnchor(accountId: 1, chatId: 10))
    }

    @Test @MainActor func onlineHeartbeatAcceptsBoundedFreshSessions() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.hb-cap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9921
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")

        let peerTag = LivePresence.selfTag(address: "partner@example.org")
        let body = try #require(LivePresence.encodeOnlinePayload(isActive: true, ttlMs: 10_000, from: peerTag))
        for i in 0..<40 {
            let sid = String(format: "%032x", i + 1)
            let frame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 1, body: body))
            store.handle(try Self.realtimeDataEvent(accountId: accountId, msgId: 2, data: frame))
        }
        #expect(store.isOnline(accountId: accountId, chatId: 10))
    }

    @Test func chooseAnchorConvergesAcrossDevicesWithOppositeLocalMessageIds() {
        let sender = LivePresence.selfTag(address: "me@example.org")
        // Same-second tie resolved identically by rfc724Mid even when local SQLite messageIds are inverted.
        let iphoneView = [
            LivePresence.AnchorCandidate(
                messageId: 100, senderTag: sender, timestamp: 2_000, rfc724Mid: "a@relay", isOutgoing: true),
            LivePresence.AnchorCandidate(
                messageId: 105, senderTag: sender, timestamp: 2_000, rfc724Mid: "b@relay", isOutgoing: true),
        ]
        let macView = [
            LivePresence.AnchorCandidate(
                messageId: 205, senderTag: sender, timestamp: 2_000, rfc724Mid: "a@relay", isOutgoing: true),
            LivePresence.AnchorCandidate(
                messageId: 200, senderTag: sender, timestamp: 2_000, rfc724Mid: "b@relay", isOutgoing: true),
        ]
        #expect(LivePresence.chooseAnchor(candidates: iphoneView)?.rfc724Mid == "b@relay")
        #expect(LivePresence.chooseAnchor(candidates: macView)?.rfc724Mid == "b@relay")

        // Newer timestamp always wins over a higher local messageId.
        let newerWins = [
            LivePresence.AnchorCandidate(
                messageId: 500, senderTag: sender, timestamp: 1_900, rfc724Mid: "z@relay", isOutgoing: true),
            LivePresence.AnchorCandidate(
                messageId: 10, senderTag: sender, timestamp: 2_100, rfc724Mid: "a@relay", isOutgoing: true),
        ]
        #expect(LivePresence.chooseAnchor(candidates: newerWins)?.timestamp == 2_100)
    }

    @Test func ownDeviceFramesDoNotConsumeTrackedSidSlots() throws {
        let myTag = LivePresence.selfTag(address: "me@example.org")
        let peerTag = LivePresence.selfTag(address: "partner@example.org")
        var reducer = PresenceFrameReducer()

        let ownTyping = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6000, from: myTag))
        let ownOnline = try #require(LivePresence.encodeOnlinePayload(isActive: true, ttlMs: 10_000, from: myTag))
        for i in 0..<40 {
            let sid = String(format: "%032x", i + 1)
            let f1 = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 1, body: ownTyping))
            let f2 = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sid, seq: 2, body: ownOnline))
            #expect(reducer.applyFrame(f1, isBot: false, isGroup: false, ignoreFrom: myTag) == nil)
            #expect(reducer.applyOnlineFrame(f2, ignoreFrom: myTag) == nil)
        }
        #expect(reducer.lastSeqBySid.isEmpty)

        let peerSid = String(repeating: "ab", count: 16)
        let peerTyping = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6000, from: peerTag))
        let peerFrame = try #require(WebxdcRealtimeFrame.encodeControl(sidHex: peerSid, seq: 1, body: peerTyping))
        let applied = reducer.applyFrame(peerFrame, isBot: false, isGroup: false, ignoreFrom: myTag)
        #expect(applied?.sid == peerSid)
        #expect(applied?.event.kind == .typing)
        #expect(reducer.lastSeqBySid.count == 1)
    }

    @Test @MainActor func peerClosingOneDeviceDoesNotClearSecondDeviceOnlineOrActivity() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.multidevice-sid.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9922
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await core.waitForMethod("send_webxdc_realtime_advertisement")

        let peerTag = LivePresence.selfTag(address: "partner@example.org")
        let sidPhone = String(repeating: "11", count: 16)
        let sidMac = String(repeating: "22", count: 16)

        let onlineActive = try #require(LivePresence.encodeOnlinePayload(isActive: true, ttlMs: 15_000, from: peerTag))
        let onlineAway = try #require(LivePresence.encodeOnlinePayload(isActive: false, from: peerTag))
        let typing = try #require(LivePresence.encodePayload(kind: .typing, ttlMs: 6_000, from: peerTag))
        let recording = try #require(LivePresence.encodePayload(kind: .recordingVoice, ttlMs: 6_000, from: peerTag))

        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPhone, seq: 1, body: onlineActive))))
        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPhone, seq: 2, body: typing))))
        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidMac, seq: 1, body: onlineActive))))
        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidMac, seq: 2, body: recording))))

        #expect(store.isOnline(accountId: accountId, chatId: 10))
        #expect(store.active(accountId: accountId, chatId: 10)?.kind == .recordingVoice)

        // Closing Mac clears only Mac's session; phone's online + typing state survives.
        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidMac, seq: 3, body: onlineAway))))
        #expect(store.isOnline(accountId: accountId, chatId: 10))
        #expect(store.active(accountId: accountId, chatId: 10)?.kind == .typing)

        // Closing phone as well clears both online and activity.
        store.handle(
            try Self.realtimeDataEvent(
                accountId: accountId, msgId: 2,
                data: try #require(WebxdcRealtimeFrame.encodeControl(sidHex: sidPhone, seq: 3, body: onlineAway))))
        #expect(!store.isOnline(accountId: accountId, chatId: 10))
        #expect(store.active(accountId: accountId, chatId: 10) == nil)
    }

    @Test @MainActor func threeStateOptInAdoptsOutgoingAnchorWhenUnsetAndRespectsExplicitOff() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.optin-adopt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9923
        let lp = LivePresence(defaults: defaults)
        let coreOutgoing = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0, anchorIsOutgoing: true)
        let events = EventDispatcher(client: coreOutgoing)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: coreOutgoing, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        // Unset device adopts when an outgoing anchor already exists.
        #expect(!lp.isEnabled(accountId: accountId, chatId: 10))
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        try await coreOutgoing.waitForMethod("send_webxdc_realtime_advertisement")
        #expect(lp.isEnabled(accountId: accountId, chatId: 10))

        // Explicit off stays off even when syncing again with an outgoing anchor present.
        lp.setEnabled(false, accountId: accountId, chatId: 10)
        #expect(lp.isExplicitlyDisabled(accountId: accountId, chatId: 10))
        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        #expect(!lp.isEnabled(accountId: accountId, chatId: 10))
    }

    @Test @MainActor func upgradeFromPreDisabledTrackingDoesNotReactivateOptedOutChat() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.optin-upgrade.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9924
        // Simulate 0.7.0 state after turning Live Status ON (anchor sent) then OFF (removed from enabledChats, no disabledChats key).
        defaults.set([String](), forKey: "digues.livePresence.enabledChats.v1")
        defaults.set(["\(accountId):10": 1_700_000_000.0], forKey: "digues.livePresence.lastAnchorSent.v1")

        let upgradeNow = Date(timeIntervalSince1970: 1_700_001_000)
        let lp = LivePresence(defaults: defaults, now: { upgradeNow })
        #expect(!lp.isEnabled(accountId: accountId, chatId: 10))
        #expect(lp.isExplicitlyDisabled(accountId: accountId, chatId: 10))
        #expect(!lp.canAdoptAnchor(timestamp: 1_700_000_000))
        #expect(lp.canAdoptAnchor(timestamp: 1_700_001_000))
        #expect(!lp.adoptIfUnset(accountId: accountId, chatId: 10))

        let coreOutgoing = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0, anchorIsOutgoing: true)
        let events = EventDispatcher(client: coreOutgoing)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: coreOutgoing, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        #expect(!lp.isEnabled(accountId: accountId, chatId: 10))

        let syncTask = store.syncHumanChat(
            accountId: accountId, chatId: 11, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await syncTask?.value
        #expect(coreOutgoing.rpcLog.contains("get_messages"))
        #expect(!lp.isEnabled(accountId: accountId, chatId: 11))
        #expect(!coreOutgoing.rpcLog.contains("send_webxdc_realtime_advertisement"))
    }

    @Test @MainActor func freshInstallDoesNotTriggerLegacyMigrationOnRelaunch() {
        let suiteName = "digues.test.fresh-relaunch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstLaunch = LivePresence(defaults: defaults, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        #expect(firstLaunch.adoptIfUnset(accountId: 1, chatId: 10))

        let secondLaunch = LivePresence(defaults: defaults, now: { Date(timeIntervalSince1970: 1_700_001_000) })
        #expect(secondLaunch.isEnabled(accountId: 1, chatId: 10))
        #expect(secondLaunch.canAdoptAnchor(timestamp: 1))
        #expect(secondLaunch.adoptIfUnset(accountId: 1, chatId: 11))
    }

    @Test @MainActor func failedAdvertisementDoesNotMarkJoinedAndRetriesOnNextSync() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.adv-retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9925
        let lp = LivePresence(defaults: defaults)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0, failAdvertisements: 1)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        // First sync fails advertisement: must not start sending online heartbeats.
        let first = store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await first?.value
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.sentRealtimePayloads.isEmpty)

        // Next sync retries advertisement on the same anchor and succeeds.
        let second = store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await second?.value
        await store.drainOperations(accountId: accountId, chatId: 10)
        #expect(core.rpcLog.filter { $0 == "send_webxdc_realtime_advertisement" }.count == 2)
        #expect(!core.sentRealtimePayloads.isEmpty)
    }

    @Test @MainActor func expiredLocalTypingIsNotReplayedOnPeerAdvertisement() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Self.makeAnchorFile(dir: dir)

        let suiteName = "digues.test.stale-typing.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountId = 9926
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1_700_000_000)
            func now() -> Date { lock.withLock { value } }
            func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
        }
        let clock = Clock()
        let now: @Sendable () -> Date = { clock.now() }

        let lp = LivePresence(defaults: defaults, now: now)
        lp.setEnabled(true, accountId: accountId, chatId: 10)

        let core = LivePresenceTestCore(anchorPath: anchorURL.path, ephemeralTimer: 0)
        let events = EventDispatcher(client: core)
        let store = PresenceStore(livePresence: lp, defaults: defaults, now: now, idleHysteresisMs: 0)
        store.attach(client: core, events: events)
        defer {
            store.forget(accountId: accountId)
            WebxdcNativeStore.shared.forget(accountId: accountId)
        }

        let joinTask = store.syncHumanChat(
            accountId: accountId, chatId: 10, isBot: false, isGroup: false, isAccepted: true, ephemeralTimer: 0)
        await joinTask?.value
        store.publish(kind: .typing, accountId: accountId, chatId: 10)
        await store.drainOperations(accountId: accountId, chatId: 10)

        // Advance past the 6s typing TTL, then simulate a peer re-advertisement.
        clock.advance(30)
        let beforeCount = core.sentRealtimePayloads.count
        let adEvent = try JSONDecoder().decode(
            CoreEvent.self,
            from: Data(
                """
                {"contextId":\(accountId),"event":{"kind":"WebxdcRealtimeAdvertisementReceived","msgId":2,"chatId":10}}
                """.utf8))
        store.handle(adEvent)
        await store.drainOperations(accountId: accountId, chatId: 10)

        let replayed = core.sentRealtimePayloads.dropFirst(beforeCount)
        let replayedTyping = replayed.contains { data in
            guard let frame = WebxdcRealtimeFrame.decodeControl(data),
                let event = PresenceEvent.parse(frame.body, isBot: false, isGroup: false)
            else { return false }
            return event.kind == .typing
        }
        #expect(!replayedTyping)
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
    let anchorIsOutgoing: Bool
    private let lock = NSLock()
    private var remainingAdFailures: Int
    private var _rpcLog: [String] = []
    private var _sentRealtimePayloads: [Data] = []
    private var waiters: [String: [(targetCount: Int, cont: CheckedContinuation<Void, Never>)]] = [:]

    var rpcLog: [String] { lock.withLock { _rpcLog } }
    var sentRealtimePayloads: [Data] { lock.withLock { _sentRealtimePayloads } }

    init(anchorPath: String, ephemeralTimer: Int, anchorIsOutgoing: Bool = false, failAdvertisements: Int = 0) {
        self.anchorPath = anchorPath
        self.ephemeralTimer = ephemeralTimer
        self.anchorIsOutgoing = anchorIsOutgoing
        self.remainingAdFailures = failAdvertisements
    }

    func waitForMethod(_ method: String, count targetCount: Int = 1) async throws {
        let alreadySeen = lock.withLock { _rpcLog.filter { $0 == method }.count >= targetCount }
        if alreadySeen { return }
        await withCheckedContinuation { cont in
            lock.withLock {
                if _rpcLog.filter({ $0 == method }).count >= targetCount {
                    cont.resume()
                } else {
                    waiters[method, default: []].append((targetCount, cont))
                }
            }
        }
    }

    private func record(_ method: String, payload: Data? = nil) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            _rpcLog.append(method)
            if let payload { _sentRealtimePayloads.append(payload) }
            let currentCount = _rpcLog.filter { $0 == method }.count
            guard let list = waiters[method] else { return [] }
            var ready: [CheckedContinuation<Void, Never>] = []
            var remaining: [(targetCount: Int, cont: CheckedContinuation<Void, Never>)] = []
            for entry in list {
                if currentCount >= entry.targetCount {
                    ready.append(entry.cont)
                } else {
                    remaining.append(entry)
                }
            }
            waiters[method] = remaining.isEmpty ? nil : remaining
            return ready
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
        if method == "send_webxdc_realtime_advertisement" {
            let shouldFail = lock.withLock { () -> Bool in
                guard remainingAdFailures > 0 else { return false }
                remainingAdFailures -= 1
                return true
            }
            if shouldFail {
                throw NSError(domain: "LivePresenceTestCore", code: 1)
            }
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
            let fromId = anchorIsOutgoing ? 1 : 5
            let addr = anchorIsOutgoing ? "me@example.org" : "partner@example.org"
            return """
                {"kind":"message","id":2,"chatId":10,"fromId":\(fromId),"text":"","state":10,
                 "timestamp":2,"sortTimestamp":2,"receivedTimestamp":2,"downloadState":"Done",
                 "file":"\(anchorPath)","fileName":"live-status.presence.xdc",
                 "sender":{"id":\(fromId),"displayName":"Partner","address":"\(addr)","color":"#5A8DEE"},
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
