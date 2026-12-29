import AppKit
import Chatmail
import Foundation
import Testing

@testable import Digues

struct SettingsSearchTests {
    @Test func aKeywordAndSectionFindTheExactControl() {
        let results = SettingsSearch.rows(for: "  BACKUP   password ")
        #expect(
            results == [
                .heading(SettingsSection.backup.title), .destination(.backup, String(localized: "Show Recovery Key")),
            ])
        #expect(SettingsSearch.rows(for: " ").contains(.destination(.backup, nil)))
        #expect(SettingsSearch.rows(for: "zzzzzz").isEmpty)
        let folderResults = SettingsSearch.rows(for: "folder tags")
        #expect(folderResults.contains(.destination(.chatFolders, String(localized: "Show Folder Tags"))))
    }

    @MainActor
    @Test func chatFoldersSearchOptionsMatchControlsWhenStoreIsPresent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Digues-search-folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = try #require(UserDefaults(suiteName: "search-folders-\(UUID().uuidString)"))
        let folders = ChatFolderStore(accountId: 1, defaults: defaults, localDirectory: dir, cloudDirectoryProvider: { nil })
        let chats = ChatListStore(client: MockRPCClient(), accountId: 1)
        let pane = SettingsDetailViewController(model: AppModel(), onBadgePreferenceChanged: {})
        pane.chatFolders = (folders, chats)
        pane.select(.chatFolders)
        let missing = SettingsSearch.options(.chatFolders).map(\.title).filter { pane.control(titled: $0) == nil }
        #expect(missing.isEmpty)
    }

    /// Profile and Link a Device only build their controls for a signed-in profile, so they are not covered here.
    @MainActor
    @Test(arguments: [
        SettingsSection.profiles, .backup, .relays, .appearance, .stickers, .privacy, .notifications, .media, .storage, .power,
        .language, .advanced, .about,
    ])
    func everySearchResultNamesAControlOnItsPage(section: SettingsSection) {
        let pane = SettingsDetailViewController(model: AppModel(), onBadgePreferenceChanged: {})
        pane.select(section)
        let missing = SettingsSearch.options(section).map(\.title).filter { pane.control(titled: $0) == nil }
        #expect(missing.isEmpty)
    }
}
