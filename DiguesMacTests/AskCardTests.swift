import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor @Suite
struct AskCardTests {
    @Test func nativeTrustContextBlocksOutgoingAndNonBotChats() async throws {
        let accountId = 94001
        let messageId = 501
        let askStore = AskStore()
        defer { WebxdcNativeStore.shared.forget(accountId: accountId) }

        let dir = FileManager.default.temporaryDirectory.appending(path: "ask-card-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let archiveURL = dir.appending(path: "ask.xdc")
        let zipData = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "native.json", data: Data(#"{"schema":1,"type":"ask","version":1}"#.utf8)),
            StickerPackInstallTests.File(name: "index.html", data: Data("<html></html>".utf8)),
        ])
        try zipData.write(to: archiveURL)

        let resolved = await WebxdcNativeStore.shared.load(
            accountId: accountId, messageId: messageId, file: archiveURL.path)
        #expect(resolved == .askV1)

        let core = AskCardMockCore(updatesJSON: Self.singleOpenJSON)
        await askStore.load(accountId: accountId, messageId: messageId, client: core)
        #expect(askStore.state(accountId: accountId, messageId: messageId)?.snapshot?.seq == 1)

        // Incoming 1:1 bot chat renders native Ask card.
        let allowed = WebxdcBubble(
            accountId: accountId, messageId: messageId,
            isOutgoing: false, isOneToOneChat: true, isPeerBot: true, ready: true, canSend: true,
            askStore: askStore)
        if case .ask(let state) = allowed.nativeCard {
            #expect(state.snapshot?.prompt == "Deploy to production?")
        } else {
            Issue.record("Expected native .ask card for incoming 1:1 bot chat")
        }

        // Outgoing, group, and non-bot chats never render natively.
        let outgoing = WebxdcBubble(
            accountId: accountId, messageId: messageId,
            isOutgoing: true, isOneToOneChat: true, isPeerBot: true, ready: true, askStore: askStore)
        let group = WebxdcBubble(
            accountId: accountId, messageId: messageId,
            isOutgoing: false, isOneToOneChat: false, isPeerBot: true, ready: true, askStore: askStore)
        let human = WebxdcBubble(
            accountId: accountId, messageId: messageId,
            isOutgoing: false, isOneToOneChat: true, isPeerBot: false, ready: true, askStore: askStore)
        #expect(outgoing.nativeCard == nil)
        #expect(group.nativeCard == nil)
        #expect(human.nativeCard == nil)
    }

    @Test func batchCardReservesTallestPageHeightAcrossPaging() throws {
        let shortQ = AskBatchQuestion(
            id: "q1", title: nil, prompt: "Short?", details: nil, selection: .single,
            options: [AskOption(id: "y", label: "Yes", description: nil, style: .primary)],
            allowFreeText: false)
        let tallQ = AskBatchQuestion(
            id: "q2", title: "Step 2", prompt: "Choose all environments that need a rollout tonight.",
            details: "This will restart background workers in each selected region.",
            selection: .multiple,
            options: [
                AskOption(id: "eu", label: "Europe West", description: "Primary cluster", style: .default),
                AskOption(id: "us", label: "US East", description: "Secondary cluster", style: .default),
                AskOption(id: "ap", label: "Asia Pacific", description: "Edge nodes", style: .default),
            ],
            allowFreeText: true)
        let snapshot = AskSnapshot(
            v: 1, seq: 2, state: .open, kind: .question, title: "Release checklist",
            questions: [shortQ, tallQ])
        let state = AskReducedState(snapshot: snapshot, pendingAction: nil)

        var draft0 = AskDraft(seq: 2)
        draft0.currentPage = 0
        var draft1 = AskDraft(seq: 2)
        draft1.currentPage = 1

        let style = ChatRowStyle()
        let layout0 = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 10, state: state, draft: draft0, errorText: nil,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 360, style: style))
        let layout1 = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 10, state: state, draft: draft1, errorText: nil,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 360, style: style))

        #expect(layout0.rect.width >= AskCardView.minimumWidth(for: 360))
        #expect(layout0.rect.height == layout1.rect.height)
        #expect(layout0.reservedBatchPageHeight == layout1.reservedBatchPageHeight)
        #expect(layout0.reservedBatchPageHeight > 120)
    }

    @Test func draftPersistsOutsideReusedRowAndResetsOnSeqChange() throws {
        let accountId = 94002
        let messageId = 502
        let askStore = AskStore()

        var draft = AskDraft(seq: 1)
        draft.selectedOptions = ["a"]
        draft.freeText = "Keep my notes"
        draft.currentPage = 1
        askStore.setDraft(draft, accountId: accountId, messageId: messageId)

        let snapshot = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Pick",
            selection: .multiple,
            options: [AskOption(id: "a", label: "Alpha", description: nil, style: .default)],
            allowFreeText: true)
        let state = AskReducedState(snapshot: snapshot, pendingAction: nil)
        let cardLayout = try #require(
            AskCardView.measure(
                accountId: accountId, messageId: messageId, state: state, draft: draft,
                errorText: nil, canSend: true, isOutgoing: false, at: .zero, maxWidth: 320, style: ChatRowStyle()))

        let cardView = AskCardView(frame: cardLayout.rect)
        cardView.configure(cardLayout)
        cardView.layoutSubtreeIfNeeded()
        // Simulate NSTableView row reuse teardown.
        cardView.teardown()

        let restored = askStore.draft(accountId: accountId, messageId: messageId, seq: 1)
        #expect(restored.selectedOptions == ["a"])
        #expect(restored.freeText == "Keep my notes")
        #expect(restored.currentPage == 1)

        // Newer seq must not inherit stale draft.
        let nextSeq = askStore.draft(accountId: accountId, messageId: messageId, seq: 2)
        #expect(nextSeq.selectedOptions.isEmpty)
        #expect(nextSeq.freeText.isEmpty)
        #expect(nextSeq.currentPage == 0)
    }

    @Test func terminalFooterStatusesMatchSpec() {
        let openSnap = AskSnapshot(v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Q")
        let pending = AskPendingAction.answer(options: ["a"], text: nil, seq: 1)
        #expect(AskCardView.statusText(for: openSnap, pendingAction: nil) == nil)
        #expect(AskCardView.statusText(for: openSnap, pendingAction: pending) == String(localized: "Sent"))

        let answered = AskSnapshot(v: 1, seq: 2, state: .answered, kind: .question, title: nil, prompt: "Q")
        let cancelled = AskSnapshot(v: 1, seq: 2, state: .cancelled, kind: .question, title: nil, prompt: "Q")
        let expired = AskSnapshot(v: 1, seq: 2, state: .expired, kind: .question, title: nil, prompt: "Q")
        #expect(AskCardView.statusText(for: answered, pendingAction: nil) == String(localized: "Answered"))
        #expect(AskCardView.statusText(for: cancelled, pendingAction: nil) == String(localized: "Cancelled"))
        #expect(AskCardView.statusText(for: expired, pendingAction: nil) == String(localized: "Expired"))
    }

    @Test func askTextFieldIsRecognizedForKeyboardIsolation() throws {
        let snapshot = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Any comments?",
            selection: .single,
            options: [AskOption(id: "ok", label: "OK", description: nil, style: .primary)],
            allowFreeText: true)
        let state = AskReducedState(snapshot: snapshot, pendingAction: nil)
        let layout = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 2, state: state, draft: AskDraft(seq: 1), errorText: nil,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 320, style: ChatRowStyle()))
        let cardView = AskCardView(frame: layout.rect)
        cardView.configure(layout)
        cardView.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = try #require(findTextView(in: cardView))
        #expect(AskCardView.isTextInputResponder(textView))
        #expect(!AskCardView.isTextInputResponder(NSTextView()))
    }

    @Test func longDetailsCollapseByDefaultAndExpandToFullHeight() throws {
        let longDetails = Array(repeating: "• Rule line describing behavior for the assistant.", count: 16).joined(
            separator: "\n")
        let snapshot = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .approval, title: "Update bot rules",
            prompt: "Update RULES.md?", details: longDetails, selection: .single,
            options: [
                AskOption(id: "approve", label: "Approve", description: nil, style: .primary),
                AskOption(id: "deny", label: "Deny", description: nil, style: .destructive),
            ],
            allowFreeText: false)
        let state = AskReducedState(snapshot: snapshot, pendingAction: nil)
        let style = ChatRowStyle()
        let collapsed = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 10, state: state, draft: AskDraft(seq: 1), errorText: nil,
                expandedDetails: [], isResolvedExpanded: false,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 340, style: style))
        let expanded = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 10, state: state, draft: AskDraft(seq: 1), errorText: nil,
                expandedDetails: ["root"], isResolvedExpanded: false,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 340, style: style))
        #expect(expanded.rect.height > collapsed.rect.height + 100)
    }

    @Test func resolvedCardIsCompactByDefaultAndExpandsOnDemand() throws {
        let snapshot = AskSnapshot(
            v: 1, seq: 2, state: .answered, kind: .approval, title: "Update bot rules",
            prompt: "Update RULES.md?", details: "Line 1\nLine 2\nLine 3", selection: .single,
            options: [
                AskOption(id: "approve", label: "Approve", description: nil, style: .primary),
                AskOption(id: "deny", label: "Deny", description: nil, style: .destructive),
            ],
            allowFreeText: false, answer: AskAnswer(options: ["approve"], text: nil))
        let state = AskReducedState(snapshot: snapshot, pendingAction: nil)
        let style = ChatRowStyle()
        let compact = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 11, state: state, draft: AskDraft(seq: 2), errorText: nil,
                expandedDetails: [], isResolvedExpanded: false,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 340, style: style))
        let expanded = try #require(
            AskCardView.measure(
                accountId: 1, messageId: 11, state: state, draft: AskDraft(seq: 2), errorText: nil,
                expandedDetails: [], isResolvedExpanded: true,
                canSend: true, isOutgoing: false, at: .zero, maxWidth: 340, style: style))
        #expect(compact.rect.height < 80)
        #expect(compact.statusText == nil)
        #expect(expanded.rect.height > compact.rect.height + 100)
    }

    private static let singleOpenJSON = """
        [{
            "serial": 1,
            "payload": {
                "v": 1,
                "seq": 1,
                "state": "open",
                "kind": "question",
                "prompt": "Deploy to production?",
                "options": [
                    {"id": "yes", "label": "Deploy", "style": "primary"},
                    {"id": "no", "label": "Cancel", "style": "destructive"}
                ]
            }
        }]
        """
}

private struct AskCardMockCore: CoreClient {
    let updatesJSON: String

    func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        if method == "get_webxdc_status_updates", let result = updatesJSON as? R {
            return result
        }
        throw CoreError.invalidResponse
    }
}
