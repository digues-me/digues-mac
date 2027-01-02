import AppKit
import Chatmail
import Testing

@testable import Digues

@Suite(.serialized)
@MainActor
struct ChatListInteractionTests {
    private func withAccount(_ body: @MainActor (CoreSession, Int, UserDefaults) async throws -> Void) async throws {
        let name = "DiguesChatListTests-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appending(path: name)
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let session = try CoreSession(directory: directory)
        let account = try await session.client.addAccount()
        _ = try await session.client.request("add_pseudo_transport", [account, "user@example.invalid"], as: CoreNull.self)
        try await body(session, account, defaults)
    }

    private func withList(_ body: @MainActor (ChatListViewController, SidebarTableView, NSWindow) async throws -> Void)
        async throws
    {
        try await withAccount { session, account, defaults in
            let foldersDir = FileManager.default.temporaryDirectory.appending(path: "DiguesListFolders-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: foldersDir) }
            let folders = ChatFolderStore(
                accountId: account, defaults: defaults, localDirectory: foldersDir, cloudDirectoryProvider: { nil })
            _ = try await session.client.addDeviceMessage(accountId: account, label: "local", text: "One unread")
            let archived = try await session.client.request("create_group_chat", [account, "Earlier", true], as: Int.self)
            _ = try await session.client.request("set_chat_visibility", [account, archived, "Archived"], as: CoreNull.self)
            let list = ChatListViewController(session: session, accountId: account, folders: folders, defaults: defaults)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 600), styleMask: [], backing: .buffered, defer: true)
            window.contentViewController = list
            await withCheckedContinuation { continuation in list.whenLoaded { continuation.resume() } }
            list.view.layoutSubtreeIfNeeded()
            let scroll = try #require(list.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let table = try #require(scroll.documentView as? SidebarTableView)
            try await body(list, table, window)
        }
    }

    private func choose(_ title: String, from menu: NSMenu) throws {
        let item = try #require(menu.item(withTitle: title))
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
    }

    @Test func droppingFilesOpensTheChatUnderThePointer() async throws {
        try await withAccount { session, account, defaults in
            let client = session.client
            let first = try await client.request("create_group_chat", [account, "First", true], as: Int.self)
            let second = try await client.request("create_group_chat", [account, "Second", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: first, text: "First")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: second, text: "Second")
            let foldersDir = FileManager.default.temporaryDirectory.appending(path: "DiguesDropFolders-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: foldersDir) }
            let folders = ChatFolderStore(
                accountId: account, defaults: defaults, localDirectory: foldersDir, cloudDirectoryProvider: { nil })
            let list = ChatListViewController(session: session, accountId: account, folders: folders, defaults: defaults)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 600), styleMask: [], backing: .buffered, defer: true)
            window.contentViewController = list
            await withCheckedContinuation { continuation in list.whenLoaded { continuation.resume() } }
            let scroll = try #require(list.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let table = try #require(scroll.documentView as? SidebarTableView)
            list.selectChat(id: second, notify: false)
            let target = table.selectedRow
            list.selectChat(id: first, notify: false)
            let board = NSPasteboard(name: .init(UUID().uuidString))
            defer { board.releaseGlobally() }
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
            try #require(board.writeObjects([url as NSURL]))
            var received: [Int] = []
            list.onDropFiles = { item, files in
                received.append(item.id)
                guard case .file(let picked)? = files.first else { Issue.record("Missing dropped file"); return }
                #expect(picked == url && files.count == 1)
            }
            #expect(!list.acceptFiles(from: board, at: -1))
            #expect(list.acceptFiles(from: board, at: target))
            #expect(received == [second] && list.selectedChatId == second)
        }
    }

    @Test func clearingHistoryPreservesTheChatAndMessagesInOtherChats() async throws {
        try await withAccount { session, account, _ in
            let client = session.client
            let target = try await client.request("create_chat_by_contact_id", [account, 1], as: Int.self)
            let other = try await client.request("create_group_chat", [account, "Other", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: target, text: "First")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: target, text: "Second")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: other, text: "Keep")
            let before = try await client.getMessageIds(accountId: account, chatId: other)
            try #require(!before.isEmpty)
            let store = ChatListStore(client: client, accountId: account)
            try await store.clearHistory(target)
            #expect(try await client.getMessageIds(accountId: account, chatId: target).isEmpty)
            #expect(try await client.getBasicChatInfo(accountId: account, chatId: target).id == target)
            #expect(try await client.getMessageIds(accountId: account, chatId: other) == before)
        }
    }

    @Test func archiveCanBeCollapsedAndHiddenWithoutOverscrollAndOpenedFromHeader() async throws {
        try await withList { list, table, _ in
            @MainActor func archiveMenu() -> NSMenu {
                let menu = NSMenu()
                list.populateRowMenu(menu, at: 0)
                return menu
            }
            let count = table.numberOfRows
            let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ArchiveRowCellView)
            #expect(cell.accessibilityLabel()?.contains("Earlier") == true)
            #expect(table.rect(ofRow: 0).height == 70)
            try choose(String(localized: "Collapse"), from: archiveMenu())
            #expect(table.rect(ofRow: 0).height == 35)
            #expect(table.view(atColumn: 0, row: 0, makeIfNecessary: true) is ArchiveLinkCellView)
            try choose(String(localized: "Hide from Chat List"), from: archiveMenu())
            #expect(table.numberOfRows == count - 1)
            list.openArchivedChats()
            #expect(list.isShowingArchived)
            #expect(table.numberOfRows == 1)
        }
    }

    @Test func swipeLocksToOneRowAndCancellationCannotCommit() async throws {
        try await withList { _, table, window in
            let reveal = try #require(table.reveal)
            let row = try #require(table.rowView(atRow: 1, makeIfNecessary: true) as? ChatListRowView)
            let center = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            let options = try #require(reveal.actions(1))
            #expect(
                options.trailing.map(\.title) == [
                    String(localized: "Archive"), String(localized: "Delete"), String(localized: "Pin"),
                ])
            var performed: [String] = []
            reveal.actions = { _ in
                RevealSet(
                    leading: options.leading,
                    trailing: options.trailing.map { option in
                        RevealAction(title: option.title, symbol: option.symbol, tone: option.tone) {
                            performed.append(option.title)
                        }
                    })
            }
            #expect(!reveal.scroll(phase: .began, dx: -4, dy: 8, at: center))
            #expect(!reveal.scroll(phase: .changed, dx: -200, dy: 0, at: center))
            #expect(row.revealOffset == 0)
            #expect(reveal.scroll(phase: .began, dx: -100, dy: 0, at: center))
            #expect(reveal.scroll(phase: .ended, dx: 0, dy: 0, at: center))
            #expect(row.revealOffset == -192)
            let tap = row.convert(NSPoint(x: row.bounds.maxX - 96, y: row.bounds.midY), to: nil)
            let click = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: tap, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            #expect(reveal.mouseDown(click))
            #expect(performed == [String(localized: "Delete")])
            #expect(reveal.scroll(phase: .began, dx: -192, dy: 0, at: center))
            let plates = try #require(row.subviews.compactMap { $0 as? RevealPlatesView }.first)
            let cell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: false))
            #expect(cell.frame.maxX == plates.frame.minX)
            #expect(reveal.scroll(phase: .changed, dx: -row.bounds.width, dy: 0, at: center))
            #expect(reveal.scroll(phase: .cancelled, dx: 0, dy: 0, at: center))
            #expect(performed.count == 1)
            #expect(reveal.scroll(phase: .began, dx: -row.bounds.width, dy: 0, at: center))
            #expect(reveal.scroll(phase: .ended, dx: 0, dy: 0, at: center))
            #expect(performed == [String(localized: "Delete"), String(localized: "Archive")])
        }
    }

    @Test func typingFromTheListStartsWithTheTypedCharacterAndEscapeRestoresFocus() async throws {
        try await withList { list, table, window in
            let header = try #require(list.view.subviews.compactMap { $0 as? SidebarHeader }.first)
            #expect(window.makeFirstResponder(table))
            let down = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: 125))
            table.keyDown(with: down)
            #expect(list.selectedChatId == nil)
            #expect((table.rowView(atRow: 0, makeIfNecessary: true) as? ChatListRowView)?.isKeyboardHighlighted == true)
            let letter = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "D", charactersIgnoringModifiers: "D",
                    isARepeat: false, keyCode: 2))
            table.keyDown(with: letter)
            let editor = try #require(header.search.currentEditor() as? NSTextView)
            #expect(header.search.stringValue == "D")
            let glyph = try #require(header.subviews.compactMap { $0 as? NSImageView }.first)
            let editingLine = header.convert(editor.visibleRect, from: editor)
            #expect(editingLine.minX >= glyph.frame.maxX)
            #expect(abs(editingLine.midY - glyph.frame.midY) <= 2)
            #expect(list.control(header.search, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            #expect(header.search.stringValue.isEmpty)
            #expect(window.firstResponder === table)
            let escape = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                    isARepeat: false, keyCode: 53))
            table.keyDown(with: escape)
            #expect(header.search.currentEditor() != nil)
        }
    }

    @Test func removingAProfileForgetsItsChatStylesAndArchiveMode() throws {
        let name = "DiguesProfileScreensTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        let photos = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: photos)
        }
        let screens = ProfileScreens()
        screens.appearance = AppearanceStore(defaults: defaults, photoDirectory: photos)
        screens.appearance.updateChat("1:10") { $0.accentId = "blue" }
        screens.appearance.updateChat("11:10") { $0.accentId = "blue" }
        for account in [1, 11] { defaults.set(ArchiveMode.hidden.rawValue, forKey: ArchiveMode.key(account)) }

        screens.forget(accountId: 1, files: nil, in: defaults)

        #expect(screens.appearance.settings.chatStyles.keys.sorted() == ["11:10"])
        #expect(defaults.object(forKey: ArchiveMode.key(1)) == nil)
        #expect(defaults.string(forKey: ArchiveMode.key(11)) == ArchiveMode.hidden.rawValue)
    }

    @Test func folderTabFiltersRowsAndIncludesArchivedChats() async throws {
        try await withList { list, table, _ in
            let groups = ChatFolder(title: "Groups", color: .green, includeCategories: [.groups])
            list.folders.create(groups)
            list.selectFolderTab(.folder(groups.id))
            #expect(table.numberOfRows == 1)
            let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ChatListCellView)
            #expect(cell.accessibilityLabel()?.contains("Earlier") == true)
        }
    }

    @Test func rowMenuOffersAddToFolderOnAllAndRemoveInFolder() async throws {
        try await withList { list, _, _ in
            let folder = ChatFolder(title: "Focus", includeCategories: [.groups])
            list.folders.create(folder)

            let allMenu = NSMenu()
            list.populateRowMenu(allMenu, at: 1)
            let addSubmenu = try #require(allMenu.item(withTitle: String(localized: "Add to Folder"))?.submenu)
            let focusItem = try #require(addSubmenu.item(withTitle: "Focus"))
            #expect(focusItem.state == .off)
            try choose("Focus", from: addSubmenu)

            let updatedMenu = NSMenu()
            list.populateRowMenu(updatedMenu, at: 1)
            let updatedSubmenu = try #require(updatedMenu.item(withTitle: String(localized: "Add to Folder"))?.submenu)
            #expect(updatedSubmenu.item(withTitle: "Focus")?.state == .on)

            list.selectFolderTab(.folder(folder.id))
            let folderMenu = NSMenu()
            list.populateRowMenu(folderMenu, at: 0)
            #expect(folderMenu.item(withTitle: String(localized: "Remove from Folder")) != nil)
            #expect(folderMenu.item(withTitle: String(localized: "Add to Folder")) == nil)
        }
    }

    @Test func folderBarHiddenWithoutFoldersInCompactAndInSearch() async throws {
        try await withList { list, _, _ in
            #expect(list.folderBar.isHidden)
            list.folders.addRecommended(.personal)
            await Task.yield()
            list.view.layoutSubtreeIfNeeded()
            #expect(!list.folderBar.isHidden)

            list.isCompact = true
            #expect(list.folderBar.isHidden)
            list.isCompact = false
            #expect(!list.folderBar.isHidden)

            list.focusSearch()
            #expect(list.folderBar.isHidden)
            list.exitSearch()
            #expect(!list.folderBar.isHidden)
        }
    }

    @Test func emptyFolderShowsFolderMessageAndDeletingFallsBackToAllChats() async throws {
        try await withList { list, table, _ in
            let empty = ChatFolder(title: "Channels", includeCategories: [.channels])
            list.folders.create(empty)
            list.selectFolderTab(.folder(empty.id))
            #expect(table.numberOfRows == 0)
            let labels = list.view.subviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }
                .compactMap { $0 as? NSTextField }
                .filter { !$0.isHidden }
                .map(\.stringValue)
            #expect(labels.contains(String(localized: "No chats in this folder")))

            list.folders.delete(empty.id)
            await Task.yield()
            #expect(list.folderTab == .allChats)
        }
    }

    @Test func openArchivedChatsWorksEvenWhenArchiveRowIsHiddenOrInAFolderTab() async throws {
        try await withList { list, table, _ in
            let folder = ChatFolder(title: "Channels", includeCategories: [.channels])
            list.folders.create(folder)
            list.selectFolderTab(.folder(folder.id))
            #expect(table.numberOfRows == 0)

            list.openArchivedChats()
            #expect(list.isShowingArchived)
            #expect(table.numberOfRows == 1)
            let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ChatListCellView)
            #expect(cell.accessibilityLabel()?.contains("Earlier") == true)
        }
    }

    @Test func reconciledPinnedOrderAndMergingBehavior() {
        // Seeding from empty follows core order.
        #expect(ChatListStore.reconciledPinnedOrder([], pinned: [10, 20]) == [10, 20])
        // Unknown pinned ids (e.g. pinned on another device) go on top; stale ids are dropped.
        #expect(ChatListStore.reconciledPinnedOrder([20, 99, 10], pinned: [30, 10, 20]) == [30, 20, 10])
        // Known order stays stable even when core order flips.
        #expect(ChatListStore.reconciledPinnedOrder([10, 20], pinned: [20, 10]) == [10, 20])
        // Failed reads / leaving / in-flight pins keep their slot; in-flight unpins aren't re-added on top.
        #expect(ChatListStore.reconciledPinnedOrder([10, 20, 30], pinned: [10, 30], retaining: [20]) == [10, 20, 30])
        #expect(ChatListStore.reconciledPinnedOrder([10, 30], pinned: [20, 10, 30], retaining: [20]) == [10, 30])

        // Reordering a folder subset only swaps those slots in the global order.
        #expect(ChatListStore.merging([30, 10], into: [10, 20, 30, 40]) == [30, 20, 10, 40])
        // Full list replaces the global order.
        #expect(ChatListStore.merging([30, 10, 20], into: [10, 20, 30]) == [30, 10, 20])
        // Missing ids in subset go first.
        #expect(ChatListStore.merging([50, 20], into: [10, 20]) == [50, 10, 20])
    }

    @Test func folderFilteringPreservesPinnedOrderAndSortsUnpinnedByRecency() throws {
        func makeItem(_ id: Int, pinned: Bool, updated: Int, archived: Bool = false) throws -> ChatListItem {
            let json = """
                {"id":\(id),"name":"Chat \(id)","color":"#5A8DEE","chatType":"Group","summaryText1":"",\
                "summaryText2":"Hi","summaryStatus":13,"freshMessageCounter":0,"lastUpdated":\(updated),"isGroup":true,\
                "isDeviceTalk":false,"isSelfTalk":false,"isArchived":\(archived),"isPinned":\(pinned),\
                "isMuted":false,"isContactRequest":false}
                """
            return try JSONDecoder().decode(ChatListItem.self, from: Data(json.utf8))
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: "DiguesPinnedFolder-\(UUID().uuidString)")
        let suite = "DiguesPinnedFolder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let folders = ChatFolderStore(accountId: 91, defaults: defaults, localDirectory: dir, cloudDirectoryProvider: { nil })
        let folder = ChatFolder(title: "Groups", includeCategories: [.groups])
        folders.create(folder)

        // Rows arrive already ordered by pinnedOrder: chat 1 (older) before chat 2 (newer).
        let rows: [ChatListStore.Row] = [
            .chat(try makeItem(1, pinned: true, updated: 100)),
            .chat(try makeItem(2, pinned: true, updated: 500)),
            .chat(try makeItem(3, pinned: false, updated: 200)),
        ]
        let archived = [try makeItem(4, pinned: false, updated: 400, archived: true)]
        let filtered = folders.filteredRows(from: rows, archivedChats: archived, for: .folder(folder.id))
        #expect(filtered.compactMap { $0.chat?.id } == [1, 2, 4, 3])
    }

    @Test func pinnedChatsKeepPositionOnNewMessagesAndArchivedStorePreservesOrder() async throws {
        try await withAccount { session, account, _ in
            defer { ChatListStore.forget(accountId: account, in: .standard) }
            ChatListStore.forget(accountId: account, in: .standard)
            let client = session.client
            let first = try await client.request("create_group_chat", [account, "First", true], as: Int.self)
            let second = try await client.request("create_group_chat", [account, "Second", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: second, text: "Older")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: first, text: "Newer")
            _ = try await client.request("set_chat_visibility", [account, first, "Pinned"], as: CoreNull.self)
            _ = try await client.request("set_chat_visibility", [account, second, "Pinned"], as: CoreNull.self)

            let store = ChatListStore(client: client, accountId: account)
            await store.load()
            let initialPinned = store.rows.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil }
            #expect(initialPinned.count == 2)

            // Send a newer message to the bottom pinned chat and reload: core flips, but store order stays fixed.
            let lower = try #require(initialPinned.last)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: lower, text: "Bump")
            let rawCoreEntries = try await client.getChatlistEntries(accountId: account, listFlags: nil)
            let rawCorePinned = rawCoreEntries.filter { initialPinned.contains($0) }
            #expect(rawCorePinned != initialPinned)
            await store.load()
            let afterBump = store.rows.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil }
            #expect(afterBump == initialPinned)

            // Pinning a third chat puts it at index 0; reordering a folder subset leaves the untouched slot in place.
            let third = try await client.request("create_group_chat", [account, "Third", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: third, text: "Third")
            await store.load()
            let thirdItem = try #require(store.rows.compactMap(\.chat).first { $0.id == third })
            store.setPinned(thirdItem, true)
            let afterThirdPin = store.rows.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil }
            #expect(afterThirdPin == [third] + initialPinned)
            store.reorderPinned([initialPinned[1], third])
            let afterSubsetReorder = store.rows.compactMap { $0.chat?.isPinned == true ? $0.chat?.id : nil }
            #expect(afterSubsetReorder == [initialPinned[1], initialPinned[0], third])

            // Loading the archived store for the same account must not clear the saved pinned order.
            let archivedStore = ChatListStore(client: client, accountId: account, archived: true)
            await archivedStore.load()
            let saved = UserDefaults.standard.array(forKey: ChatListStore.pinnedOrderKey(account)) as? [Int]
            #expect(saved == [initialPinned[1], initialPinned[0], third])
        }
    }

    @MainActor
    private final class StubDraggingInfo: NSObject, @MainActor NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingSource: Any?
        let draggingLocation: NSPoint
        let draggingDestinationWindow: NSWindow?
        var draggingSourceOperationMask: NSDragOperation = .every
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight = .none

        init(pasteboard: NSPasteboard, source: Any?, location: NSPoint = .zero, window: NSWindow? = nil) {
            self.draggingPasteboard = pasteboard
            self.draggingSource = source
            self.draggingLocation = location
            self.draggingDestinationWindow = window
        }

        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSequenceNumber: Int { 0 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
    }

    @Test func macDragToReorderPinnedChatsReordersAndGuardsNonPinnedRows() async throws {
        try await withAccount { session, account, defaults in
            defer { ChatListStore.forget(accountId: account, in: .standard) }
            ChatListStore.forget(accountId: account, in: .standard)
            let client = session.client
            let archived = try await client.request("create_group_chat", [account, "Archived", true], as: Int.self)
            _ = try await client.request("set_chat_visibility", [account, archived, "Archived"], as: CoreNull.self)
            let pinA = try await client.request("create_group_chat", [account, "Pin A", true], as: Int.self)
            let pinB = try await client.request("create_group_chat", [account, "Pin B", true], as: Int.self)
            let normal = try await client.request("create_group_chat", [account, "Normal", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: pinA, text: "A")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: pinB, text: "B")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: normal, text: "N")
            _ = try await client.request("set_chat_visibility", [account, pinA, "Pinned"], as: CoreNull.self)
            _ = try await client.request("set_chat_visibility", [account, pinB, "Pinned"], as: CoreNull.self)

            let foldersDir = FileManager.default.temporaryDirectory.appending(path: "DiguesPinDrag-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: foldersDir) }
            let folders = ChatFolderStore(
                accountId: account, defaults: defaults, localDirectory: foldersDir, cloudDirectoryProvider: { nil })
            let list = ChatListViewController(session: session, accountId: account, folders: folders, defaults: defaults)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 600), styleMask: [], backing: .buffered, defer: true)
            window.contentViewController = list
            await withCheckedContinuation { continuation in list.whenLoaded { continuation.resume() } }
            list.view.layoutSubtreeIfNeeded()
            let scroll = try #require(list.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let table = try #require(scroll.documentView as? SidebarTableView)

            // Row 0 is the archive row, rows 1..2 are pinned, row 3 is unpinned.
            #expect(list.tableView(table, pasteboardWriterForRow: 0) == nil)
            let firstWriter = try #require(list.tableView(table, pasteboardWriterForRow: 1) as? NSPasteboardItem)
            let firstRaw = try #require(firstWriter.string(forType: ChatListViewController.pinnedChatDragType))
            let firstId = try #require(Int(firstRaw.split(separator: ":").last ?? ""))
            let secondWriter = try #require(list.tableView(table, pasteboardWriterForRow: 2) as? NSPasteboardItem)
            let secondRaw = try #require(secondWriter.string(forType: ChatListViewController.pinnedChatDragType))
            let secondId = try #require(Int(secondRaw.split(separator: ":").last ?? ""))
            #expect(list.tableView(table, pasteboardWriterForRow: 3) == nil)

            // validateDrop: same-table pinned drag returns .move, foreign source or foreign account returns [].
            let pinBoard = NSPasteboard(name: .init(UUID().uuidString))
            defer { pinBoard.releaseGlobally() }
            pinBoard.declareTypes([ChatListViewController.pinnedChatDragType], owner: nil)
            pinBoard.setString(firstRaw, forType: ChatListViewController.pinnedChatDragType)
            let localDrag = StubDraggingInfo(pasteboard: pinBoard, source: table, window: window)
            #expect(list.tableView(table, validateDrop: localDrag, proposedRow: 0, proposedDropOperation: .above) == .move)
            #expect(list.tableView(table, validateDrop: localDrag, proposedRow: 99, proposedDropOperation: .on) == .move)
            let foreignTableDrag = StubDraggingInfo(pasteboard: pinBoard, source: NSTableView(), window: window)
            #expect(list.tableView(table, validateDrop: foreignTableDrag, proposedRow: 1, proposedDropOperation: .above) == [])
            let otherAccountBoard = NSPasteboard(name: .init(UUID().uuidString))
            defer { otherAccountBoard.releaseGlobally() }
            otherAccountBoard.declareTypes([ChatListViewController.pinnedChatDragType], owner: nil)
            otherAccountBoard.setString("\(account + 999):\(firstId)", forType: ChatListViewController.pinnedChatDragType)
            let otherAccountDrag = StubDraggingInfo(pasteboard: otherAccountBoard, source: table, window: window)
            #expect(list.tableView(table, validateDrop: otherAccountDrag, proposedRow: 1, proposedDropOperation: .above) == [])

            // File drops still validate as .copy on a chat row.
            list.onDropFiles = { _, _ in }
            let fileBoard = NSPasteboard(name: .init(UUID().uuidString))
            defer { fileBoard.releaseGlobally() }
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
            try #require(fileBoard.writeObjects([url as NSURL]))
            let rowCenter = table.convert(
                NSPoint(x: table.rect(ofRow: 1).midX, y: table.rect(ofRow: 1).midY), to: nil)
            let fileDrag = StubDraggingInfo(pasteboard: fileBoard, source: nil, location: rowCenter, window: window)
            #expect(list.tableView(table, validateDrop: fileDrag, proposedRow: 1, proposedDropOperation: .on) == .copy)

            // Dropping the first pinned chat past the pinned band clamps to the end of the pinned band and swaps them.
            #expect(list.tableView(table, acceptDrop: localDrag, row: 99, dropOperation: .above))
            let afterSwap = UserDefaults.standard.array(forKey: ChatListStore.pinnedOrderKey(account)) as? [Int]
            #expect(afterSwap == [secondId, firstId])

            // Dropping an unpinned chat id is refused.
            #expect(!list.acceptPinnedDrop(chatId: normal, at: 1))

            // In archived mode, pinned chat drops are refused.
            list.openArchivedChats()
            #expect(list.tableView(table, validateDrop: localDrag, proposedRow: 0, proposedDropOperation: .above) == [])
        }
    }

    @Test func macNoOpAndEndedPinnedDragNeverLeavesHiddenRowOrBlankGap() async throws {
        try await withAccount { session, account, defaults in
            defer { ChatListStore.forget(accountId: account, in: .standard) }
            ChatListStore.forget(accountId: account, in: .standard)
            let client = session.client
            let pinA = try await client.request("create_group_chat", [account, "Pin A", true], as: Int.self)
            let pinB = try await client.request("create_group_chat", [account, "Pin B", true], as: Int.self)
            let normal = try await client.request("create_group_chat", [account, "Normal", true], as: Int.self)
            _ = try await client.miscSendTextMessage(accountId: account, chatId: pinA, text: "A")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: pinB, text: "B")
            _ = try await client.miscSendTextMessage(accountId: account, chatId: normal, text: "N")
            _ = try await client.request("set_chat_visibility", [account, pinA, "Pinned"], as: CoreNull.self)
            _ = try await client.request("set_chat_visibility", [account, pinB, "Pinned"], as: CoreNull.self)

            let foldersDir = FileManager.default.temporaryDirectory.appending(path: "DiguesPinGap-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: foldersDir) }
            let folders = ChatFolderStore(
                accountId: account, defaults: defaults, localDirectory: foldersDir, cloudDirectoryProvider: { nil })
            let list = ChatListViewController(session: session, accountId: account, folders: folders, defaults: defaults)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 600), styleMask: [], backing: .buffered, defer: true)
            window.contentViewController = list
            await withCheckedContinuation { continuation in list.whenLoaded { continuation.resume() } }
            list.view.layoutSubtreeIfNeeded()
            let scroll = try #require(list.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let table = try #require(scroll.documentView as? SidebarTableView)

            // Rows 0..1 are pinned, row 2 is unpinned.
            let firstWriter = try #require(list.tableView(table, pasteboardWriterForRow: 0) as? NSPasteboardItem)
            let firstRaw = try #require(firstWriter.string(forType: ChatListViewController.pinnedChatDragType))
            let firstId = try #require(Int(firstRaw.split(separator: ":").last ?? ""))
            let secondWriter = try #require(list.tableView(table, pasteboardWriterForRow: 1) as? NSPasteboardItem)
            let secondRaw = try #require(secondWriter.string(forType: ChatListViewController.pinnedChatDragType))
            let secondId = try #require(Int(secondRaw.split(separator: ":").last ?? ""))

            // No-op drops (same slot or dragging the last pinned chat into the unpinned area) must return false
            // so NSTableView (.gap feedback) closes the gap and restores the dragged row instead of hiding it.
            #expect(!list.acceptPinnedDrop(chatId: firstId, at: 0))
            #expect(!list.acceptPinnedDrop(chatId: firstId, at: 1))
            #expect(!list.acceptPinnedDrop(chatId: secondId, at: 1))
            #expect(!list.acceptPinnedDrop(chatId: secondId, at: 2))
            #expect(!list.acceptPinnedDrop(chatId: secondId, at: 99))

            // Valid drop synchronously moves the row inside the table before any async observation turn.
            let secondRowBefore = try #require(table.rowView(atRow: 1, makeIfNecessary: true))
            #expect(list.acceptPinnedDrop(chatId: secondId, at: 0))
            #expect(table.rowView(atRow: 0, makeIfNecessary: false) === secondRowBefore)
            let firstRowAfter = try #require(table.rowView(atRow: 0, makeIfNecessary: false) as? ChatListRowView)
            let lastPinnedRowAfter = try #require(table.rowView(atRow: 1, makeIfNecessary: false) as? ChatListRowView)
            #expect(firstRowAfter.separatorX != 0)
            #expect(lastPinnedRowAfter.separatorX == 0)

            // Post-drag cleanup restores any row left hidden, faded, or highlighted by AppKit after a drag ends.
            lastPinnedRowAfter.isHidden = true
            lastPinnedRowAfter.alphaValue = 0
            lastPinnedRowAfter.isTargetForDropOperation = true
            list.finishRowDragSession()
            #expect(!lastPinnedRowAfter.isHidden)
            #expect(lastPinnedRowAfter.alphaValue == 1)
            #expect(!lastPinnedRowAfter.isTargetForDropOperation)
        }
    }
}
