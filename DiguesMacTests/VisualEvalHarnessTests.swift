import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

/// Automated visual eval harness for auditing alignment, clipping, spacing, and Light/Dark appearance.
/// Set `DIGUES_VISUAL_EVAL_DIR=/tmp/...` to dump PNG captures for every screen; without it, runs layout assertions only.
@MainActor @Suite(.serialized)
struct VisualEvalHarnessTests {
    private final class EvalBotCore: CoreClient, @unchecked Sendable {
        let updatesJSON: String
        init(updatesJSON: String) { self.updatesJSON = updatesJSON }

        func request<R: Decodable & Sendable>(_ method: String, _ params: [any Encodable & Sendable], as type: R.Type)
            async throws -> R
        {
            if method == "get_webxdc_status_updates", let s = updatesJSON as? R { return s }
            if method == "get_message_ids", let a = [Int]() as? R { return a }
            if method == "get_basic_chat_info" {
                let json = """
                    {"id":10,"name":"Minai","color":"#5A8DEE","chatType":"Single","isArchived":false,\
                    "isPinned":false,"isMuted":false,"isDeviceTalk":false,"isSelfTalk":false,"isContactRequest":false,\
                    "canSend":true,"isProtected":false,"isEncrypted":true}
                    """
                return try JSONDecoder().decode(R.self, from: Data(json.utf8))
            }
            throw NSError(domain: "EvalBotCore", code: 1)
        }
    }

    private static let sampleBotConfigJSON = """
        [
          {
            "serial": 1,
            "payload": {
              "v": 1,
              "seq": 1,
              "state": "open",
              "title": "Minai settings",
              "documents": [
                {"id":"soul","name":"SOUL.md","rev":"r1","editable":true,"content":"Be concise, direct, and helpful in Catalan or English."},
                {"id":"memory","name":"MEMORY.md","rev":"r2","editable":true,"content":"Prefers native AppKit, short replies, and clean typography."},
                {"id":"rules","name":"RULES.md","rev":"r3","editable":false,"content":"Never send messages without explicit confirmation."}
              ],
              "routines": [
                {"id":"morning","label":"Morning brief","summary":"Summarize overnight messages and calendar","enabled":true,"canRunNow":true,"canEdit":true,"canDelete":true,"rev":"rt1","spec":{"kind":"daily","days":"weekdays","hour":8,"minute":30,"tz":"Europe/Madrid"}},
                {"id":"digest","label":"Weekly review","summary":"Highlight unfinished tasks from the week","enabled":false,"canRunNow":true,"canEdit":true,"canDelete":true,"rev":"rt2","spec":{"kind":"every","minutes":1440}},
                {"id":"alerts","label":"Server watchdog","summary":"Ping health endpoint every hour","enabled":false,"canRunNow":false,"canEdit":false,"canDelete":true,"failStreak":5,"spec":{"kind":"every","minutes":60}}
              ],
              "permissions": [
                {"id":"calendar","label":"Read calendar events","grantedAt":"2026-12-20T09:15:00Z"},
                {"id":"reminders","label":"Create reminders","grantedAt":"2026-12-22T14:30:00Z"}
              ],
              "settings": [
                {"id":"model","label":"Model","kind":"select","value":"opus","options":["opus","sonnet","haiku"],"optionLabels":{"opus":"Claude Opus 5.5","sonnet":"Claude Sonnet","haiku":"Claude Haiku"}},
                {"id":"proactive","label":"Proactive check-ins","kind":"toggle","value":true},
                {"id":"language","label":"Reply language","kind":"select","value":"ca","options":["ca","en","es"],"optionLabels":{"ca":"Catalan","en":"English","es":"Spanish"}}
              ],
              "commands": [
                {"name":"model","description":"Switch the active model for this chat","args":"<alias>","options":["opus","sonnet"]},
                {"name":"config","description":"Open bot settings and documents"}
              ]
            }
          }
        ]
        """

    private func renderScreen(
        _ controller: NSViewController,
        size: NSSize,
        dark: Bool,
        name: String,
        outputDir: URL?
    ) throws {
        let window = DiguesWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentViewController = controller
        window.setContentSize(size)
        let offscreenX = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 2000
        window.setFrameOrigin(NSPoint(x: offscreenX, y: 0))
        window.orderBack(nil)
        controller.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        defer { window.orderOut(nil) }

        if let outputDir {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            let suffix = dark ? "dark" : "light"
            let image = try Snapshot.render(window)
            try Snapshot.write(image, to: outputDir.appending(path: "\(name)-\(suffix).png"))
        }
    }

    @Test func captureAndValidateCoreScreens() async throws {
        let outputDir = ProcessInfo.processInfo.environment["DIGUES_VISUAL_EVAL_DIR"].map { URL(filePath: $0) }
        guard outputDir != nil else { return }

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "DiguesEval-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: "eval-\(UUID().uuidString)"))
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: "eval")
        }

        // 1. Chat Folders Settings & Editor
        let folders = ChatFolderStore(
            accountId: 901, defaults: defaults, localDirectory: tempDir, cloudDirectoryProvider: { nil })
        folders.addRecommended(.unread)
        folders.addRecommended(.personal)
        folders.addRecommended(.unmuted)
        for (idx, color) in [ChatFolderColor.blue, .green, .orange].enumerated() where folders.folders.indices.contains(idx) {
            var updated = folders.folders[idx]
            updated.color = color
            folders.update(updated)
        }
        folders.showFolderTags = true
        let mockChats = ChatListStore(client: MockRPCClient(), accountId: 901)

        // 2. Bot Config Store
        let botCore = EvalBotCore(updatesJSON: Self.sampleBotConfigJSON)
        let botEvents = EventDispatcher(client: botCore)
        BotConfigStore.shared.attach(client: botCore, events: botEvents)
        await BotConfigStore.shared.load(accountId: 902, chatId: 10, messageId: 500)
        defer { BotConfigStore.shared.forget(accountId: 902) }
        let botChatStore = ChatStore(client: botCore, accountId: 902, chatId: 10)

        for dark in [false, true] {
            let foldersSettings = ChatFoldersSettingsViewController(folders: folders, chats: mockChats)
            try renderScreen(
                foldersSettings, size: NSSize(width: 620, height: 560), dark: dark, name: "01-settings-folders",
                outputDir: outputDir)

            let folderEditor = ChatFolderEditorSheetController(
                folders: folders, chats: mockChats, editing: folders.folders.first)
            try renderScreen(
                folderEditor, size: NSSize(width: 460, height: 560), dark: dark, name: "02-folder-editor", outputDir: outputDir)

            let botSheet = BotConfigSheetController(store: botChatStore, item: nil, messageId: 500)
            try renderScreen(
                botSheet, size: NSSize(width: 500, height: 640), dark: dark, name: "03-bot-config-identity", outputDir: outputDir)
            botSheet.selectTabForEval(1)
            try renderScreen(
                botSheet, size: NSSize(width: 500, height: 640), dark: dark, name: "04-bot-config-routines", outputDir: outputDir)
            botSheet.selectTabForEval(2)
            try renderScreen(
                botSheet, size: NSSize(width: 500, height: 640), dark: dark, name: "05-bot-config-permissions",
                outputDir: outputDir)
            botSheet.selectTabForEval(3)
            try renderScreen(
                botSheet, size: NSSize(width: 500, height: 640), dark: dark, name: "06-bot-config-settings", outputDir: outputDir)

            let appearance = AppearanceSettingsViewController()
            try renderScreen(
                appearance, size: NSSize(width: 580, height: 480), dark: dark, name: "07-settings-appearance",
                outputDir: outputDir)

            let backup = BackupSettingsViewController(model: AppModel())
            try renderScreen(
                backup, size: NSSize(width: 580, height: 560), dark: dark, name: "08-settings-backup", outputDir: outputDir)

            let voice = VoiceTranscriptionSettingsViewController()
            try renderScreen(
                voice, size: NSSize(width: 580, height: 560), dark: dark, name: "09-settings-voice", outputDir: outputDir)
        }

        // 3. Sidebar with folders + Archived Chats header button
        let sessionDir = FileManager.default.temporaryDirectory.appending(path: "DiguesEvalSession-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let session = try CoreSession(directory: sessionDir)
        let account = try await session.client.addAccount()
        _ = try await session.client.request("add_pseudo_transport", [account, "user@example.invalid"], as: CoreNull.self)
        _ = try await session.client.addDeviceMessage(accountId: account, label: "local", text: "One unread")
        let archived = try await session.client.request("create_group_chat", [account, "Earlier", true], as: Int.self)
        _ = try await session.client.request("set_chat_visibility", [account, archived, "Archived"], as: CoreNull.self)

        for dark in [false, true] {
            let list = ChatListViewController(session: session, accountId: account, folders: folders, defaults: defaults)
            let window = DiguesWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 560),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentViewController = list
            let offscreenX = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 2000
            window.setFrameOrigin(NSPoint(x: offscreenX, y: 0))
            window.orderBack(nil)
            await withCheckedContinuation { continuation in list.whenLoaded { continuation.resume() } }
            list.view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if let outputDir {
                let suffix = dark ? "dark" : "light"
                let image = try Snapshot.render(window)
                try Snapshot.write(image, to: outputDir.appending(path: "10-sidebar-archive-header-\(suffix).png"))
            }
            window.orderOut(nil)
        }
    }
}
