import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor @Suite("Presence header, clear history plan, and unread/silent-pack suppression")
struct PresenceHeaderTests {
    private static func writeNativePack(type: String) throws -> URL {
        let manifest = Data(#"{"schema":1,"type":"\#(type)","version":1}"#.utf8)
        let data = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "native.json", data: manifest),
            StickerPackInstallTests.File(name: "index.html", data: Data("<html></html>".utf8)),
        ])
        let url = FileManager.default.temporaryDirectory.appending(path: "test-\(type)-\(UUID().uuidString).xdc")
        try data.write(to: url)
        return url
    }

    @Test func chatChangeClearPreservesSilentBotPacksAndCallsMarkNoticed() async throws {
        let presenceFile = try Self.writeNativePack(type: "presence")
        let avatarFile = try Self.writeNativePack(type: "bot-avatar")
        defer {
            try? FileManager.default.removeItem(at: presenceFile)
            try? FileManager.default.removeItem(at: avatarFile)
        }

        let core = FakeChatCore(singleContactId: 42, isBotPeer: true)
        core.setIds([1, 2, 3, 4, 5])
        core.setIncoming([2, 3, 4, 5])
        // 1: outgoing regular text, 2: incoming regular text
        // 3: incoming silent presence pack, 4: incoming silent bot-avatar pack
        // 5: pending incoming config pack under 1 MiB
        core.setViewType(3, "Webxdc")
        core.setApp(3, file: presenceFile.path)
        core.setFileName(3, "bot.presence.xdc")

        core.setViewType(4, "Webxdc")
        core.setApp(4, file: avatarFile.path)
        core.setFileName(4, "bot.avatar.xdc")

        core.setViewType(5, "Webxdc")
        core.setDownloadState(5, "Available")
        core.setFileBytes(5, 32_768)
        core.setFileName(5, "bot.config.xdc")

        try await ChatChange.clear.perform(client: core, accountId: 1, chatId: 10)

        #expect(core.deletedForMe == [[1, 2]])
        #expect(core.calls("marknoticed_chat") == 1)
    }

    @Test func chatChangeClearPreservesHumanLiveStatusAnchorAndCallsMarkNoticed() async throws {
        let anchorFile = try Self.writeNativePack(type: "presence")
        defer { try? FileManager.default.removeItem(at: anchorFile) }

        let core = FakeChatCore(singleContactId: 42, isBotPeer: false)
        core.setIds([10, 11, 12])
        core.setIncoming([11, 12])
        // 10: outgoing text, 11: incoming text, 12: incoming verified live-status anchor
        core.setViewType(12, "Webxdc")
        core.setApp(12, file: anchorFile.path)
        core.setFileName(12, "live-status.presence.xdc")

        try await ChatChange.clear.perform(client: core, accountId: 1, chatId: 10)

        #expect(core.deletedForMe == [[10, 11]])
        #expect(core.calls("marknoticed_chat") == 1)
    }

    @Test func firstUnreadIdSkipsHiddenSilentPacksAndServicePills() throws {
        let servicePill = HistoryItem.service(
            id: 2, text: LivePresence.serviceText(isOutgoing: false, peerName: "Ada"),
            systemImage: "dot.radiowaves.left.and.right")
        let readMessage = try ChatHistoryFixture.message(3, text: "Earlier", from: 42, fields: ["state": 16])
        let firstVisibleUnread = try ChatHistoryFixture.message(5, text: "Hello", from: 42, fields: ["state": 10])
        let secondVisibleUnread = try ChatHistoryFixture.message(6, text: "Follow-up", from: 42, fields: ["state": 10])

        // Suppose message id 4 was a hidden silent bot pack omitted from historyItems.
        let items: [HistoryItem] = [
            .day(.now, firstMessageId: 2),
            servicePill,
            .message(readMessage, position: .standalone, showsName: false, showsAvatar: false, groupColumn: false, key: 3),
            .message(
                firstVisibleUnread, position: .standalone, showsName: false, showsAvatar: false, groupColumn: false, key: 5),
            .message(
                secondVisibleUnread, position: .standalone, showsName: false, showsAvatar: false, groupColumn: false, key: 6),
        ]

        #expect(ChatHistoryView.firstUnreadId(in: items) == 5)
    }

    @Test func liveStatusServicePillHasClickableSettingsTarget() {
        let entry = ChatHistoryEntry.item(
            .service(
                id: 99, text: LivePresence.serviceText(isOutgoing: true, peerName: "Ada"),
                systemImage: "dot.radiowaves.left.and.right"))
        var liveOptions = ChatRowOptions()
        liveOptions.isLiveStatusAnchor = true
        let layout = ChatRowLayout(entry: entry, width: 320, style: ChatRowStyle(), options: liveOptions)
        let hasTarget = layout.targets.contains {
            if case .liveStatusSettings = $0.action { true } else { false }
        }
        #expect(hasTarget)

        let plainEntry = ChatHistoryEntry.item(.service(id: 100, text: "Encryption enabled", systemImage: "lock.fill"))
        let plainLayout = ChatRowLayout(entry: plainEntry, width: 320, style: ChatRowStyle(), options: ChatRowOptions())
        #expect(plainLayout.targets.isEmpty)
    }

    @Test func silentBotPackIncomingDetectionSuppressesUnreads() async throws {
        let presenceFile = try Self.writeNativePack(type: "presence")
        defer { try? FileManager.default.removeItem(at: presenceFile) }

        let core = FakeChatCore(singleContactId: 42, isBotPeer: true)
        core.setIds([20, 21, 22])
        core.setIncoming([20, 21, 22])
        core.setViewType(20, "Webxdc")
        core.setApp(20, file: presenceFile.path)
        core.setFileName(20, "bot.presence.xdc")

        core.setViewType(21, "Webxdc")
        core.setDownloadState(21, "Available")
        core.setFileBytes(21, 64_000)
        core.setFileName(21, "bot.config.xdc")

        let chat = try await core.getFullChatById(accountId: 1, chatId: 10)
        let silentDownloaded = await MessageNotification.isSilentNativeBotApp(chat, accountId: 1, msgId: 20, client: core)
        let silentPending = await MessageNotification.isSilentNativeBotApp(chat, accountId: 1, msgId: 21, client: core)
        let regularText = await MessageNotification.isSilentNativeBotApp(chat, accountId: 1, msgId: 22, client: core)

        #expect(silentDownloaded)
        #expect(silentPending)
        #expect(!regularText)
    }

    @Test func chatHeaderPromotesNativeBotWithAvatarToCenteredBotHeader() async throws {
        let core = FakeChatCore(singleContactId: 42, isBotPeer: true)
        let baseChat = try await core.getFullChatById(accountId: 1, chatId: 10)
        var chatDict = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(baseChat)) as? [String: Any])
        chatDict["profileImage"] = "/tmp/fake-bot-avatar.png"
        let botChat = try JSONDecoder().decode(ChatInfo.self, from: JSONSerialization.data(withJSONObject: chatDict))
        let botPeer = try await core.peerContact(accountId: 1, contactId: 42)

        let header = ChatHeaderView(frame: CGRect(x: 0, y: 0, width: 640, height: ChatHeaderView.height))
        var heightChanged = false
        header.onHeightChange = { heightChanged = true }
        header.onBotConfig = {}

        header.show(
            chat: botChat, peer: botPeer, item: nil,
            botAvatar: nil, presence: nil,
            isOneToOneBotChat: true, hasNativeSupport: true,
            reserveLiveStatusWidth: false)

        #expect(header.isBotHeader)
        #expect(header.preferredHeight == ChatHeaderView.botHeight)
        #expect(heightChanged)

        // In a narrow chat pane, the centered pill sits below the actions capsule and must fit NSTextField's full cellSize.
        var namedDict = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(botChat)) as? [String: Any])
        namedDict["name"] = "El Llopet"
        let namedBot = try JSONDecoder().decode(ChatInfo.self, from: JSONSerialization.data(withJSONObject: namedDict))
        header.frame = CGRect(x: 0, y: 0, width: 360, height: ChatHeaderView.botHeight)
        header.show(
            chat: namedBot, peer: botPeer, item: nil,
            botAvatar: nil, presence: nil,
            isOneToOneBotChat: true, hasNativeSupport: true,
            reserveLiveStatusWidth: false)
        header.layoutSubtreeIfNeeded()
        let probe = NSTextField(labelWithString: "El Llopet")
        probe.font = MacTypography.chatHeaderTitle
        let requiredCellWidth = ceil(probe.cell?.cellSize.width ?? probe.intrinsicContentSize.width)
        #expect(header.titlePillWidth >= requiredCellWidth + 32)

        // Switching to a human chat returns to the standard capsule header.
        header.show(
            chat: baseChat, peer: nil, item: nil,
            botAvatar: nil, presence: nil,
            isOneToOneBotChat: false, hasNativeSupport: false,
            reserveLiveStatusWidth: true)

        #expect(!header.isBotHeader)
        #expect(header.preferredHeight == ChatHeaderView.height)
    }

    @Test func chatHeaderRendersOnlineAndAnimatedHumanPresenceStates() async throws {
        let core = FakeChatCore(singleContactId: 42, isBotPeer: false)
        let chat = try await core.getFullChatById(accountId: 1, chatId: 10)
        let peer = try await core.peerContact(accountId: 1, contactId: 42)

        let states: [(name: String, presence: PresenceStore.ActivePresence?, online: Bool, expectedIndicator: Bool)] = [
            ("online", nil, true, false),
            (
                "typing",
                PresenceStore.ActivePresence(kind: .typing, label: nil, actor: nil, ttlMs: 6000, receivedAt: .now),
                true, true
            ),
            (
                "choosing_sticker",
                PresenceStore.ActivePresence(
                    kind: .choosingSticker, label: nil, actor: nil, ttlMs: 6000, receivedAt: .now),
                true, true
            ),
            (
                "uploading_photo",
                PresenceStore.ActivePresence(
                    kind: .uploadingPhoto, label: nil, actor: nil, ttlMs: 15000, receivedAt: .now),
                true, true
            ),
        ]

        let shotDir = ProcessInfo.processInfo.environment["DIGUES_PRESENCE_SHOT_DIR"]
        for entry in states {
            let header = ChatHeaderView(frame: CGRect(x: 0, y: 0, width: 520, height: ChatHeaderView.height))
            header.setAccent(.systemBlue)
            header.show(
                chat: chat, peer: peer, item: nil,
                botAvatar: nil, presence: entry.presence, isOnline: entry.online,
                isOneToOneBotChat: false, hasNativeSupport: false,
                reserveLiveStatusWidth: true)
            header.layoutSubtreeIfNeeded()
            let indicator = header.subviews.compactMap { ($0 as? NSGlassEffectView)?.contentView }
                .flatMap(\.subviews)
                .compactMap { $0 as? ChatActivityIndicatorView }
                .first
            let foundIndicator = try #require(indicator)
            #expect(foundIndicator.isHidden == !entry.expectedIndicator)

            if let shotDir {
                let container = NSView(frame: CGRect(x: 0, y: 0, width: 520, height: ChatHeaderView.height))
                container.wantsLayer = true
                container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                container.appearance = NSAppearance(named: .darkAqua)
                container.addSubview(header)
                header.layoutSubtreeIfNeeded()
                if let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) {
                    container.cacheDisplay(in: container.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try png.write(to: URL(fileURLWithPath: "\(shotDir)/\(entry.name).png"))
                    }
                }
            }
        }
    }
}
