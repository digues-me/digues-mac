import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor
struct ChatFolderEditorTests {
    private func makeChat(id: Int, name: String, chatType: String = "Single") throws -> ChatListItem {
        let json = """
            {"id":\(id),"name":"\(name)","color":"#5A8DEE","chatType":"\(chatType)","summaryText1":"",\
            "summaryText2":"Hi","summaryStatus":13,"freshMessageCounter":0,"isGroup":\(chatType == "Group"),\
            "isDeviceTalk":false,"isSelfTalk":false,"isArchived":false,"isPinned":false,\
            "isMuted":false,"isContactRequest":false}
            """
        return try JSONDecoder().decode(ChatListItem.self, from: Data(json.utf8))
    }

    @Test func saveRequiresNonBlankNameAndTrimsOnSave() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Digues-editor-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try #require(UserDefaults(suiteName: "editor-\(UUID().uuidString)"))
        let folders = ChatFolderStore(accountId: 1, defaults: defaults, localDirectory: dir, cloudDirectoryProvider: { nil })
        let chats = ChatListStore(client: MockRPCClient(), accountId: 1)

        let existing = ChatFolder(title: "   ", includeCategories: [.groups])
        let editor = ChatFolderEditorSheetController(folders: folders, chats: chats, editing: existing)
        _ = editor.view
        #expect(!editor.saveButton.isEnabled)

        editor.nameField.stringValue = "  Work  "
        editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.nameField))
        #expect(editor.saveButton.isEnabled)

        editor.saveTapped()
        #expect(folders.folders.first?.title == "Work")
    }

    @Test func excludingAnIncludedChatRemovesItFromIncludedList() throws {
        let marta = try makeChat(id: 14, name: "Marta")
        var draft = ChatFolder(title: "Focus")
        ChatFolderEditorSheetController.toggleChat(marta, mode: .include, in: &draft)
        #expect(draft.includedChatIds == [14])
        #expect(draft.excludedChatIds.isEmpty)

        ChatFolderEditorSheetController.toggleChat(marta, mode: .exclude, in: &draft)
        #expect(draft.includedChatIds.isEmpty)
        #expect(draft.includedChatKeys.isEmpty)
        #expect(draft.excludedChatIds == [14])
        #expect(draft.excludedChatKeys == [marta.folderSyncKey])
    }
}
