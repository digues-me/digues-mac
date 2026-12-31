import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor @Suite(.timeLimit(.minutes(1)))
struct MacMediaSpoilerTests {
    @Test func tileCoverAndDirectAccessEnforceSpoilerAndViewOncePolicy() throws {
        let suite = "MacMediaSpoilerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = MacMediaSpoilerState(defaults: defaults)

        let plain = try ChatHistoryFixture.message(1, fields: ["viewType": "Image", "fileName": "photo.jpg"])
        let spoiler = try ChatHistoryFixture.message(2, fields: ["viewType": "Image", "fileName": "SPOILER_image.jpg"])
        let incomingViewOnce = try ChatHistoryFixture.message(
            3, from: 2, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])
        let outgoingViewOnce = try ChatHistoryFixture.message(
            4, from: 1, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])

        #expect(state.tileCover(for: plain, accountId: 1, isSelfTalk: false) == .none)
        #expect(state.allowsDirectMediaAccess(for: plain, accountId: 1, isSelfTalk: false))

        #expect(state.tileCover(for: spoiler, accountId: 1, isSelfTalk: false) == .spoiler)
        #expect(!state.allowsDirectMediaAccess(for: spoiler, accountId: 1, isSelfTalk: false))
        state.reveal(accountId: 1, messageId: spoiler.id)
        #expect(state.tileCover(for: spoiler, accountId: 1, isSelfTalk: false) == .none)
        #expect(state.allowsDirectMediaAccess(for: spoiler, accountId: 1, isSelfTalk: false))

        #expect(state.tileCover(for: incomingViewOnce, accountId: 1, isSelfTalk: false) == .viewOnce)
        #expect(!state.allowsDirectMediaAccess(for: incomingViewOnce, accountId: 1, isSelfTalk: false))
        state.markViewed(accountId: 1, messageId: incomingViewOnce.id)
        #expect(state.tileCover(for: incomingViewOnce, accountId: 1, isSelfTalk: false) == .viewed)
        #expect(!state.allowsDirectMediaAccess(for: incomingViewOnce, accountId: 1, isSelfTalk: false))

        // Synced outgoing View Once stays locked outside Saved Messages.
        #expect(state.tileCover(for: outgoingViewOnce, accountId: 1, isSelfTalk: false) == .viewOnce)
        #expect(!state.allowsDirectMediaAccess(for: outgoingViewOnce, accountId: 1, isSelfTalk: false))
    }

    @Test func viewerFilterExcludesUnrevealedSpoilersAndAllViewOnce() throws {
        let suite = "MacMediaSpoilerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = MacMediaSpoilerState(defaults: defaults)

        let plain = try ChatHistoryFixture.message(1, fields: ["viewType": "Image", "fileName": "photo.jpg"])
        let hiddenSpoiler = try ChatHistoryFixture.message(2, fields: ["viewType": "Image", "fileName": "SPOILER_image.jpg"])
        let revealedSpoiler = try ChatHistoryFixture.message(3, fields: ["viewType": "Image", "fileName": "SPOILER_image.jpg"])
        let viewOnce = try ChatHistoryFixture.message(
            4, from: 2, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])

        state.reveal(accountId: 1, messageId: revealedSpoiler.id)
        let visible = state.visibleViewerMessages(from: [plain, hiddenSpoiler, revealedSpoiler, viewOnce], accountId: 1)
        #expect(visible.map(\.id) == [1, 3])
    }

    @Test func requestRevealLocksOutgoingAndAlreadyViewedAndAuthenticatesIncoming() async throws {
        let suite = "MacMediaSpoilerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = MacMediaSpoilerState(defaults: defaults)

        let outgoing = try ChatHistoryFixture.message(
            10, from: 1, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])
        let incoming = try ChatHistoryFixture.message(
            11, from: 2, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])

        var authCalls = 0
        let auth: @Sendable (String) async throws -> Void = { _ in
            await MainActor.run { authCalls += 1 }
        }

        #expect(await state.requestReveal(outgoing, accountId: 1, isSelfTalk: false, authenticate: auth) == false)
        #expect(authCalls == 0)

        #expect(await state.requestReveal(incoming, accountId: 1, isSelfTalk: false, authenticate: auth) == true)
        #expect(authCalls == 1)

        state.markViewed(accountId: 1, messageId: incoming.id)
        #expect(await state.requestReveal(incoming, accountId: 1, isSelfTalk: false, authenticate: auth) == false)
        #expect(authCalls == 1)
    }

    @Test func viewOnceViewerDisablesExportAndConsumesExactlyOnceOnClose() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "VIEWONCE_image.tiff")
        try #require(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation).write(to: url)

        let message = try ChatHistoryFixture.message(
            20, from: 2, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg", "file": url.path])
        let item = try #require(ChatPreviewItem(message))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let host = try #require(window.contentView)
        let viewer = ChatQuickLookView(files: [item], index: 0, isViewOnce: true)
        viewer.frame = host.bounds
        var dismissCount = 0
        viewer.onViewOnceDismiss = { dismissCount += 1 }
        host.addSubview(viewer)

        #expect(viewer.more.isHidden)
        #expect(viewer.actionMenu() == nil)

        viewer.closePreview()
        viewer.closePreview()
        #expect(dismissCount == 1)
    }

    @Test func chatStoreBlocksPinningAndUnloadedForwardingOfViewOnce() async throws {
        let viewOnce = try ChatHistoryFixture.message(
            50, from: 2, fields: ["viewType": "Image", "fileName": "VIEWONCE_image.jpg"])
        let normal = try ChatHistoryFixture.message(51, from: 2, fields: ["viewType": "Text", "text": "hello"])
        let core = ViewOnceGuardCore(messages: [50: viewOnce, 51: normal])
        let store = ChatStore(client: core, accountId: 1, chatId: 10)

        await store.setPinned(viewOnce, true)
        #expect(core.pinnedCalls.isEmpty)

        await store.setPinned(viewOnce, false)
        #expect(core.pinnedCalls == [ViewOnceGuardCore.PinCall(id: 50, isPinned: false)])

        // Neither message is in store.messages; forward must fetch and drop View Once (50) while allowing normal (51).
        let forwarded = await store.forward([50, 51], to: 20)
        #expect(forwarded)
        #expect(core.forwardedIds == [[51]])
    }
}

private final class ViewOnceGuardCore: CoreClient, @unchecked Sendable {
    struct PinCall: Equatable {
        let id: Int
        let isPinned: Bool
    }

    let messages: [Int: ChatMessage]
    var pinnedCalls: [PinCall] = []
    var forwardedIds: [[Int]] = []

    init(messages: [Int: ChatMessage]) {
        self.messages = messages
    }

    func request<R: Decodable & Sendable>(_ method: String, _ params: [any Encodable & Sendable], as: R.Type) async throws -> R {
        switch method {
        case "get_messages":
            let ids = try #require(params[1] as? [Int])
            var result: [Int: MessageResult] = [:]
            for id in ids {
                if let msg = messages[id] { result[id] = .message(msg) }
            }
            return try #require(result as? R)
        case "set_pinned_message_state":
            let id = try #require(params[1] as? Int)
            let state = try #require(params[2] as? Bool)
            pinnedCalls.append(PinCall(id: id, isPinned: state))
            return try JSONDecoder().decode(R.self, from: Data("null".utf8))
        case "forward_messages":
            let ids = try #require(params[1] as? [Int])
            forwardedIds.append(ids)
            return try JSONDecoder().decode(R.self, from: Data("null".utf8))
        default:
            return try JSONDecoder().decode(R.self, from: Data("null".utf8))
        }
    }
}
