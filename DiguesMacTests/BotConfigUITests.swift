import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct BotConfigUITests {
    private func makePeer(id: Int, name: String, isBot: Bool, status: String = "") throws -> PeerContact {
        let json = """
            {"id":\(id),"address":"bot\(id)@example.org","displayName":\(String(reflecting: name)),
             "color":"#4A86E8","isVerified":false,"isBot":\(isBot),"status":\(String(reflecting: status)),
             "lastSeen":0,"wasSeenRecently":false,"isBlocked":false}
            """
        return try JSONDecoder().decode(PeerContact.self, from: Data(json.utf8))
    }

    private func makeMessage(id: Int, from: Int, text: String) throws -> ChatMessage {
        let state = from == 1 ? 26 : 10
        let json = """
            {"id":\(id),"chatId":10,"fromId":\(from),"text":\(String(reflecting: text)),"state":\(state),
             "timestamp":1795990000,"sortTimestamp":1795990000,"receivedTimestamp":0,
             "sender":{"id":\(from),"displayName":"Bot","address":"bot@example.org","color":"#4A86E8"},
             "viewType":"Text","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":false,"systemMessageType":"Unknown"}
            """
        return try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
    }

    @Test func autocompletePrefersCommandOptionsThenCommandsBeforeMentions() {
        let commands = [
            BotCommand(name: "model", description: "Switch model", args: "<alias>", options: ["gpt", "claude"]),
            BotCommand(name: "config", description: "Open settings", args: nil, options: []),
        ]
        let roster = MentionRoster(members: [
            .init(id: 5, name: "model", address: "m@example.org", color: nil, avatarPath: nil)
        ])

        let cmdContent = ChatAutocompleteView.Content.forInput(
            "/mo", selection: NSRange(location: 3, length: 0), roster: roster, allowsSearch: true, botCommands: commands)
        #expect(cmdContent == .suggestions(nil, [.command(commands[0])]))

        let optContent = ChatAutocompleteView.Content.forInput(
            "/model ", selection: NSRange(location: 7, length: 0), roster: roster, allowsSearch: true, botCommands: commands)
        #expect(
            optContent
                == .suggestions(
                    nil,
                    [
                        .commandOption(BotCommandOption(command: commands[0], value: "gpt")),
                        .commandOption(BotCommandOption(command: commands[0], value: "claude")),
                    ]))

        let blocked = ChatAutocompleteView.Content.forInput(
            "/mo", selection: NSRange(location: 3, length: 0), roster: roster, allowsSearch: false, botCommands: commands)
        #expect(blocked == nil)
    }

    @Test func composerPickBehaviourHandlesCommandsWithArgsOptionsAndImmediateSend() async throws {
        let suite = "BotConfigUITests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let draftDir = FileManager.default.temporaryDirectory.appending(path: suite)
        let core = FakeChatCore()
        core.setIds([1])
        let store = ChatStore(
            client: core, accountId: 721, chatId: 10, linkPreviewDefaults: defaults, draftDirectory: draftDir)
        await store.loadNow()

        let composer = ChatComposerView(store: store)
        let history = ChatHistoryView(store: store)
        let bounds = CGRect(x: 0, y: 0, width: 540, height: 360)
        let pane = ChatPaneView(frame: bounds, history: history, composer: composer)
        let window = DiguesWindow(contentRect: bounds, styleMask: [], backing: .buffered, defer: false)
        window.setFrameOrigin(CGPoint(x: (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 2000, y: 0))
        window.contentView = pane
        pane.addSubview(history)
        pane.addSubview(composer)
        pane.addSubview(composer.autocomplete)
        composer.bind()
        history.bind()
        pane.layoutSubtreeIfNeeded()

        defer {
            composer.leave()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: draftDir)
            window.orderOut(nil)
        }

        let modelCmd = BotCommand(name: "model", description: "Switch model", args: "<alias>", options: ["gpt", "claude"])
        let askCmd = BotCommand(name: "ask", description: "Ask a question", args: "<question>", options: [])
        let configCmd = BotCommand(name: "config", description: "Open settings", args: nil, options: [])
        composer.botCommands = [modelCmd, askCmd, configCmd]
        composer.focus()

        let editor = composer.editor
        func type(_ text: String) {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            pane.layoutSubtreeIfNeeded()
        }

        // 1. Command with options inserts "/model " without sending and opens option suggestions.
        type("/mod")
        try #require(!composer.autocomplete.isHidden)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "/model ")
        #expect(core.sent.isEmpty)
        #expect(!composer.autocomplete.isHidden)

        // 2. Picking a commandOption sets "/model gpt" and sends immediately.
        core.hold("send_msg#1")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await core.waitUntilHeld("send_msg#1")
        core.release("send_msg#1")
        await store.loadNow()
        #expect(core.sent.last?.text == "/model gpt")

        // 3. Command with args (no options) inserts "/ask " without sending.
        type("/as")
        try #require(!composer.autocomplete.isHidden)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "/ask ")
        #expect(core.sent.count == 1)

        // 4. Command with no options and no args sets "/config" and sends immediately.
        core.hold("send_msg#2")
        type("/con")
        try #require(!composer.autocomplete.isHidden)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await core.waitUntilHeld("send_msg#2")
        core.release("send_msg#2")
        await store.loadNow()
        #expect(core.sent.last?.text == "/config")
    }

    @Test func effectiveBotCommandsPrefersOpenSnapshotInOneToOneBotChat() throws {
        let bot = try makePeer(id: 5, name: "Muse", isBot: true, status: "/help - Show help")
        let human = try makePeer(id: 6, name: "Alice", isBot: false, status: "/help - Not a bot")
        let messages = [try makeMessage(id: 1, from: 5, text: "Try /legacy")]
        let openSnapshot = BotConfigSnapshot(
            seq: 2,
            state: .open,
            title: "Muse Settings",
            notice: nil,
            documents: [],
            routines: [],
            settings: [],
            commands: [
                BotConfigCommand(name: "model", description: "Switch model", args: "<alias>", options: ["gpt"]),
                BotConfigCommand(name: "config", description: "Settings", args: nil, options: []),
            ]
        )
        let closedSnapshot = BotConfigSnapshot(
            seq: 3, state: .closed, title: "Muse Settings", notice: nil, documents: [], routines: [], settings: [],
            commands: openSnapshot.commands
        )

        // 1:1 bot chat with open snapshot uses structured commands.
        let fromOpen = ChatViewController.effectiveBotCommands(
            isSingleChat: true, peer: bot, bots: [bot], messages: messages, configSnapshot: openSnapshot)
        #expect(fromOpen.map(\.name) == ["model", "config"])
        #expect(fromOpen.first?.options == ["gpt"])
        #expect(fromOpen.first?.bot?.id == 5)

        // Closed snapshot falls back to merged status + seen commands.
        let fromClosed = ChatViewController.effectiveBotCommands(
            isSingleChat: true, peer: bot, bots: [bot], messages: messages, configSnapshot: closedSnapshot)
        #expect(fromClosed.map(\.name) == ["help", "legacy"])

        // Group chat never uses 1:1 bot-config snapshot commands; falls back to merge.
        let fromGroup = ChatViewController.effectiveBotCommands(
            isSingleChat: false, peer: nil, bots: [bot], messages: messages, configSnapshot: openSnapshot)
        #expect(fromGroup.map(\.name) == ["help", "legacy"])

        // Non-bot 1:1 chat produces no commands.
        let fromHuman = ChatViewController.effectiveBotCommands(
            isSingleChat: true, peer: human, bots: [], messages: messages, configSnapshot: openSnapshot)
        #expect(fromHuman.isEmpty)
    }
}
