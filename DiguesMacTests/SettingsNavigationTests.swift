import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

@MainActor
struct SettingsNavigationTests {
    @Test func backRestoresTheParentAndChangingSectionClearsItsSubpages() throws {
        let pane = SettingsDetailViewController(model: AppModel(), onBadgePreferenceChanged: {})
        pane.select(.about)
        let root = try #require(pane.children.first)
        let child = NSViewController.blank()
        pane.push(child, title: "Child")
        #expect(pane.children == [child])

        pane.pop()
        #expect(pane.children == [root])

        pane.push(child, title: "Child")
        pane.select(.profiles)
        pane.pop()
        #expect(pane.children.count == 1)
        #expect(pane.children.first is ProfilesSettingsViewController)
    }

    @Test func chatFoldersShowsSignInNoteWithoutStoreAndTableWithStore() throws {
        let pane = SettingsDetailViewController(model: AppModel(), onBadgePreferenceChanged: {})
        pane.select(.chatFolders)
        #expect(!(pane.children.first is ChatFoldersSettingsViewController))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Digues-nav-folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try #require(UserDefaults(suiteName: "nav-folders-\(UUID().uuidString)"))
        let folders = ChatFolderStore(accountId: 1, defaults: defaults, localDirectory: dir, cloudDirectoryProvider: { nil })
        folders.addRecommended(.personal)
        let chats = ChatListStore(client: MockRPCClient(), accountId: 1)

        let signedInPane = SettingsDetailViewController(model: AppModel(), onBadgePreferenceChanged: {})
        signedInPane.chatFolders = (folders, chats)
        signedInPane.select(.chatFolders)
        let page = try #require(signedInPane.children.first as? ChatFoldersSettingsViewController)
        #expect(page.foldersTable.numberOfRows == 2)
    }
}
