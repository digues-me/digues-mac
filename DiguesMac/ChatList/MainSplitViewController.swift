import AppKit
import Chatmail

/// Sidebar with the chat list and the chat pane.
@MainActor
final class MainSplitViewController: NSSplitViewController {
    let folders: ChatFolderStore
    let list: ChatListViewController
    let sidebar: SidebarViewController
    var minimumPaneWidth: CGFloat {
        MacMetrics.sidebarWidth + splitView.dividerThickness + (splitViewItems.last?.minimumThickness ?? 350)
    }

    private static let compactWidth: CGFloat = 88
    private var restoredWidth = false
    private var expandedWidth: CGFloat {
        get { max(MacMetrics.sidebarWidth, UserDefaults.standard.double(forKey: "MacExpandedSidebarWidth")) }
        set { UserDefaults.standard.set(newValue, forKey: "MacExpandedSidebarWidth") }
    }

    private let session: CoreSession
    private let accountId: Int
    private let model: AppModel
    let lockSession: MacChatLockSession
    private let detailHost = DetailHostController()
    private lazy var settingsPane = SettingsDetailViewController(model: model) { [weak self] in self?.onBadgeChange?() }
    var onBadgeChange: (() -> Void)?
    var onNavigate: (() -> Void)?
    var onRelock: (() -> Void)?
    private var routeLoop: ObservationLoop?
    private var profileAddressLoop: ObservationLoop?
    private var lastProfileAddress: String?
    private var eventToken: UUID?
    private var switching: Task<Void, Never>?
    private var opening: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var webxdcRouteTask: Task<Void, Never>?
    private weak var loadingChat: ChatViewController?
    private static let cachedChatLimit = 16
    private static let prewarmChatLimit = 4
    private var chatCache: [Int: ChatViewController] = [:]
    private var chatCacheOrder: [Int] = []
    private var requestedId: Int?
    private var requestedMessage: Int?
    /// Chat ID of the locked chat currently unlocked and displayed in the detail pane.
    private var openLockedChatId: Int?
    private var lockSessionLockToken: UUID?
    private var lockSessionStateToken: UUID?
    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    var onShowInfo: ((Int) -> Void)? {
        didSet {
            if let chat = detailHost.currentChat { installInfo(in: chat) }
            for chat in chatCache.values { installInfo(in: chat) }
        }
    }

    init(
        session: CoreSession, accountId: Int, model: AppModel, lockSession: MacChatLockSession = .shared
    ) {
        self.session = session
        self.accountId = accountId
        self.model = model
        self.lockSession = lockSession
        let temp = ProcessInfo.processInfo.arguments.contains("-DiguesTempStore")
        let folders =
            temp
            ? ChatFolderStore(
                accountId: accountId,
                localDirectory: FileManager.default.temporaryDirectory.appending(path: "digues-temp-\(getpid())/ChatFolders"),
                cloudDirectoryProvider: { nil })
            : ChatFolderStore(
                accountId: accountId,
                profileAddress: model.profiles.profiles.first { $0.id == accountId }?.address)
        if Snapshot.isEnabled, ProcessInfo.processInfo.arguments.contains("-DiguesSnapshotFolders"), !folders.hasFolders {
            for preset in RecommendedChatFolder.allCases { folders.addRecommended(preset) }
            let palette: [ChatFolderColor] = [.blue, .green, .orange]
            for (index, folder) in folders.folders.prefix(palette.count).enumerated() {
                var colored = folder
                colored.color = palette[index]
                folders.update(colored)
            }
            folders.showFolderTags = true
        }
        self.folders = folders
        list = ChatListViewController(session: session, accountId: accountId, folders: folders)
        sidebar = SidebarViewController(chats: list, session: session, accountId: accountId)
        super.init(nibName: nil, bundle: nil)
        splitView = CardSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        let column = NSSplitViewItem(viewController: sidebar)
        column.minimumThickness = Self.compactWidth
        column.canCollapse = false
        // Window resizes go to the chat pane; the sidebar keeps its width.
        column.holdingPriority = NSLayoutConstraint.Priority(rawValue: 260)
        let detail = NSSplitViewItem(viewController: detailHost)
        detail.minimumThickness = 350
        addSplitViewItem(column)
        addSplitViewItem(detail)
        sidebar.onExpand = { [weak self] in self?.setCompact(false) }
        list.onExpand = sidebar.onExpand
        list.selfName = { [model, accountId] in model.profiles.name(of: accountId) }
        list.onOpenChat = { [weak self] item in self?.open(item) }
        list.onToggleLockChat = { [weak self] item, targetLocked in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                if await self.model.setChatLocked(targetLocked, accountId: self.accountId, chatId: item.id) {
                    self.handleChatLockToggled(chatId: item.id, locked: targetLocked)
                }
            }
        }
        list.onDropFiles = { [weak self] item, sources in
            guard let self else { return }
            open(item)
            if let opening {
                Task { [weak self] in
                    await opening.value
                    guard let self, let current = detailHost.currentChat, current.store.chatId == item.id,
                        requestedId == item.id
                    else { return }
                    current.composer.stage(sources)
                }
            } else if let chat = detailHost.currentChat, chat.store.chatId == item.id {
                chat.composer.stage(sources)
            }
        }
        list.onRequestOpenChat = { [weak self] in self?.open(chatId: $0, messageId: $1) }
        list.onEditFolder = { [weak self] folder in
            guard let self else { return }
            let sheet = ChatFolderEditorSheetController(
                folders: self.folders, chats: self.list.chatStore, editing: folder)
            self.presentAsSheet(sheet)
        }
        list.onShowFolderSettings = { [weak self] in
            self?.settingsPane.focusFoldersOnAppear = true
            self?.showSettings(section: .chatFolders)
        }
        list.onLockChats = { [weak self] in self?.lockChatsNow() }
        sidebar.onTabChange = { [weak self] tab in self?.tabChanged(tab) }
        sidebar.settings.onSelect = { [weak self] in self?.settingsPane.select($0, option: $1) }
        sidebar.onOpenChat = { [weak self] in self?.open(chatId: $0) }
        settingsPane.chatFolders = (folders, list.chatStore)
        ConnectionStatus.shared.refresh(client: session.client, accountId: accountId)
        eventToken = session.macEvents.register { [weak self] event in
            guard let self, event.contextId == self.accountId || event.kind == .overflow else { return }
            if event.kind == .connectivityChanged || event.kind == .overflow {
                ConnectionStatus.shared.refresh(client: self.session.client, accountId: self.accountId)
            }
        }
        routeLoop = ObservationLoop { [weak self] in
            guard let self, let route = self.model.chatToOpen, route.accountId == self.accountId,
                case .ready(self.accountId) = self.model.phase
            else { return }
            self.model.chatToOpen = nil
            self.handleRoute(route)
        }
        lastProfileAddress = model.profiles.profiles.first { $0.id == accountId }?.address
        profileAddressLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            let address = self.model.profiles.profiles.first { $0.id == self.accountId }?.address
            guard address != self.lastProfileAddress else { return }
            self.lastProfileAddress = address
            self.folders.updateProfileAddress(address)
            self.folders.syncNow()
            let lockSync = self.model.ensureChatLockSync(accountId: self.accountId)
            lockSync.syncNow()
        }
        folders.syncNow()
        let lockSync = model.ensureChatLockSync(accountId: accountId)
        lockSync.syncNow()
        model.onRemoteLockedChats = { [weak self] remoteAccountId, chatIds in
            guard let self, remoteAccountId == self.accountId else { return }
            for chatId in chatIds { self.evictFromCache(chatId: chatId) }
            self.lockSession.lock()
            self.relockOpenChatIfNeeded(onlyIfIn: Set(chatIds))
            self.onRelock?()
        }
        lockSessionLockToken = lockSession.addLockObserver { [weak self] in
            self?.relockOpenChatIfNeeded()
            self?.onRelock?()
        }
        lockSessionStateToken = lockSession.addStateObserver { [weak self] in
            self?.updateLockButtonVisibility()
        }
        updateLockButtonVisibility()
        if !Snapshot.isEnabled {
            list.whenLoaded { [weak self] in self?.prewarmTopChats() }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        installRelockObservers()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        syncPrivacyCoverForVisibleChat()
    }

    @objc private func appDidBecomeActive() {
        folders.syncNow()
        model.chatLockSync?.syncNow()
    }

    @objc private func windowDidBecomeKey(_ note: Notification) {
        guard let win = note.object as? NSWindow, win === view.window else { return }
        syncPrivacyCoverForVisibleChat()
    }

    @objc private func windowWillClose(_ note: Notification) {
        guard let win = note.object as? NSWindow, win === view.window else { return }
        if lockSession.isUnlocked(accountId: accountId) {
            MacPrivacyCover.clearOpenLockedChats()
        } else {
            relockOpenChatIfNeeded()
        }
    }

    private func installRelockObservers() {
        let center = NotificationCenter.default
        appObservers.append(
            center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.lockSession.isUnlocked(accountId: self.accountId) else { return }
                    self.relockOpenChatIfNeeded()
                }
            })
        center.addObserver(
            self, selector: #selector(windowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.lockChatsNow() }
            })
        workspaceObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.lockChatsNow() }
            })
        distributedObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.lockChatsNow() }
            })
    }

    var canLockChatsNow: Bool {
        lockSession.isUnlocked(accountId: accountId) || openLockedChatId != nil
    }

    func lockChatsNow() {
        lockSession.lock()
        relockOpenChatIfNeeded()
        onRelock?()
        updateLockButtonVisibility()
    }

    private func updateLockButtonVisibility() {
        list.showsLockChatsButton = canLockChatsNow
    }

    private func syncPrivacyCoverForVisibleChat() {
        guard let chatId = detailHost.currentChat?.store.chatId,
            ChatLockPreferences.isLocked(accountId: accountId, chatId: chatId)
        else {
            openLockedChatId = nil
            MacPrivacyCover.clearOpenLockedChats()
            updateLockButtonVisibility()
            return
        }
        guard lockSession.isUnlocked(accountId: accountId) || openLockedChatId == chatId else {
            relockOpenChatIfNeeded()
            return
        }
        openLockedChatId = chatId
        if view.window?.isVisible != false {
            MacPrivacyCover.clearOpenLockedChats()
            MacPrivacyCover.markLockedChatOpen(accountId: accountId, chatId: chatId)
        }
        updateLockButtonVisibility()
    }

    /// Closes any currently open or pending locked chat and evicts it from memory so re-opening requires authentication.
    func relockOpenChatIfNeeded(onlyIfIn targets: Set<Int>? = nil) {
        let pendingId = requestedId
        let activeId = detailHost.currentChat?.store.chatId
        let retainedId = detailHost.retainedChat?.store.chatId
        let lockedIds = [openLockedChatId, activeId, retainedId, pendingId].compactMap { id -> Int? in
            guard let id else { return nil }
            let isLocked = openLockedChatId == id || ChatLockPreferences.isLocked(accountId: accountId, chatId: id)
            guard isLocked else { return nil }
            if let targets, !targets.contains(id) { return nil }
            return id
        }
        guard !lockedIds.isEmpty else { return }
        opening?.cancel()
        opening = nil
        loadingChat?.abandonPreload()
        loadingChat = nil
        for chatId in Set(lockedIds) {
            evictFromCache(chatId: chatId)
            if requestedId == chatId {
                requestedId = nil
                requestedMessage = nil
            }
            if detailHost.currentChat?.store.chatId == chatId || detailHost.retainedChat?.store.chatId == chatId {
                detailHost.setChat(nil)
                list.clearSelection(ifChat: chatId)
            }
        }
        openLockedChatId = nil
        MacPrivacyCover.clearOpenLockedChats()
        updateLockButtonVisibility()
        onRelock?()
    }

    func handleChatLockToggled(chatId: Int, locked: Bool) {
        if locked {
            evictFromCache(chatId: chatId)
            if detailHost.currentChat?.store.chatId == chatId {
                openLockedChatId = chatId
                if lockSession.timeout != .immediately {
                    lockSession.unlock(accountId: accountId)
                }
                MacPrivacyCover.markLockedChatOpen(accountId: accountId, chatId: chatId)
            }
        } else {
            if openLockedChatId == chatId { openLockedChatId = nil }
            MacPrivacyCover.unmarkLockedChat(accountId: accountId, chatId: chatId)
        }
        updateLockButtonVisibility()
    }

    private func evictFromCache(chatId: Int) {
        if let cached = chatCache.removeValue(forKey: chatId) {
            if cached !== detailHost.currentChat && cached !== detailHost.retainedChat { cached.abandonPreload() }
        }
        chatCacheOrder.removeAll { $0 == chatId }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !restoredWidth, splitView.bounds.width >= Self.compactWidth + 350 else { return }
        restoredWidth = true
        setCompact(UserDefaults.standard.bool(forKey: "MacCompactSidebar"))
    }

    func toggleSidebarWidth() { setCompact(!sidebar.isCompact) }

    private func setCompact(_ compact: Bool) {
        splitView.setPosition(compact ? Self.compactWidth : expandedWidth, ofDividerAt: 0)
        recordWidth()
    }

    override func splitView(_ splitView: NSSplitView, constrainSplitPosition proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat
    {
        proposed < (Self.compactWidth + MacMetrics.sidebarWidth) / 2 ? Self.compactWidth : max(MacMetrics.sidebarWidth, proposed)
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        if restoredWidth { recordWidth() }
    }

    private func recordWidth() {
        guard let width = splitView.subviews.first?.frame.width, width > 0 else { return }
        let compact = width < (Self.compactWidth + MacMetrics.sidebarWidth) / 2
        if sidebar.isCompact != compact {
            sidebar.isCompact = compact
            UserDefaults.standard.set(compact, forKey: "MacCompactSidebar")
        }
        if !compact, width >= MacMetrics.sidebarWidth, expandedWidth != width { expandedWidth = width }
    }

    func quickSwitch() {
        guard view.window?.attachedSheet == nil else { return }
        switching?.cancel()
        switching = Task { [weak self, list] in
            let switcher = await list.makeQuickSwitcher { [weak self] id in
                guard let self, case .ready(accountId) = model.phase, view.window != nil else { return }
                sidebar.show(.chats)
                open(chatId: id)
            }
            guard !Task.isCancelled, let self, case .ready(accountId) = model.phase, let window = view.window,
                window.attachedSheet == nil
            else { return }
            switcher.present(in: window)
        }
    }

    private func tabChanged(_ tab: SidebarTabBar.Tab) {
        onNavigate?()
        let sessionUnlocked = lockSession.isUnlocked(accountId: accountId)
        if tab != .chats, !sessionUnlocked {
            relockOpenChatIfNeeded()
        }
        if tab == .settings {
            if settingsPane.section == nil { settingsPane.select(sidebar.settings.selection) }
            detailHost.show(settingsPane)
            MacPrivacyCover.clearOpenLockedChats()
        } else {
            if let chatId = detailHost.retainedChat?.store.chatId,
                ChatLockPreferences.isLocked(accountId: accountId, chatId: chatId),
                !sessionUnlocked, openLockedChatId != chatId
            {
                relockOpenChatIfNeeded()
            }
            detailHost.showChatPane()
            syncPrivacyCoverForVisibleChat()
        }
        updateLockButtonVisibility()
    }

    func showSettings(section: SettingsSection?) {
        if let section { sidebar.settings.select(section) }
        sidebar.show(.settings)
    }

    func open(_ item: ChatListItem) { open(chatId: item.id, item: item, messageId: nil) }

    func open(chatId: Int, messageId: Int? = nil) {
        if sidebar.selectedTab == .settings { sidebar.show(.chats) }
        list.selectChat(id: chatId, notify: false)
        open(chatId: chatId, item: nil, messageId: messageId)
    }

    var currentChatId: Int? { detailHost.currentChat?.store.chatId }
    func findInChat() { detailHost.currentChat?.findInChat() }

    func startCall(in chat: ChatInfo, video: Bool) {
        guard model.phase == .ready(accountId: accountId) else { return }
        if model.calls.call != nil { model.calls.showCurrentCall(); return }
        model.calls.start(accountId: accountId, chat: chat, video: video)
    }

    private func installInfo(in chat: ChatViewController) {
        let chatId = chat.store.chatId
        chat.onShowInfo = onShowInfo.map { callback in { callback(chatId) } }
        chat.onOpenProfile = onShowInfo
    }

    private func rememberChat(_ chat: ChatViewController) {
        let id = chat.store.chatId
        guard !ChatLockPreferences.isLocked(accountId: accountId, chatId: id) else { return }
        chatCache[id] = chat
        chatCacheOrder.removeAll { $0 == id }
        chatCacheOrder.append(id)
        var attempts = 0
        while chatCacheOrder.count > Self.cachedChatLimit, attempts < chatCacheOrder.count {
            attempts += 1
            let evictedId = chatCacheOrder.removeFirst()
            if evictedId == detailHost.currentChat?.store.chatId {
                chatCacheOrder.append(evictedId)
            } else {
                chatCache.removeValue(forKey: evictedId)?.abandonPreload()
            }
        }
    }

    private func makeChatController(chatId: Int, item: ChatListItem?, messageId: Int?) -> ChatViewController {
        let next = ChatViewController(session: session, accountId: accountId, chatId: chatId, item: item, messageId: messageId)
        next.onCall = { [weak self, weak next] video in
            guard let store = next?.store, CallManager.canCall(store.chat, peer: store.peer), let chat = store.chat else {
                return
            }
            self?.startCall(in: chat, video: video)
        }
        installInfo(in: next)
        next.selfName = { [model, accountId] in model.profiles.name(of: accountId) }
        next.profiles = { [model] in model.profiles.profiles }
        next.onDeleted = { [weak self] in self?.chatWasDeleted($0) }
        next.onOpenChat = { [weak self] in self?.open(chatId: $0) }
        return next
    }

    private func prewarmTopChats() {
        guard prewarmTask == nil, !Snapshot.isEnabled else { return }
        let candidates: [ChatListItem] = Array(
            list.chatStore.rows.compactMap { row -> ChatListItem? in
                guard case .chat(let item) = row,
                    !ChatLockPreferences.isLocked(accountId: accountId, chatId: item.id)
                else { return nil }
                return item
            }.prefix(Self.prewarmChatLimit))
        guard !candidates.isEmpty else { return }
        prewarmTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            for item in candidates {
                guard let self, !Task.isCancelled, case .ready(self.accountId) = self.model.phase else { return }
                guard self.chatCache[item.id] == nil, self.requestedId != item.id,
                    self.chatCache.count < Self.cachedChatLimit
                else { continue }
                let size = self.detailHost.view.bounds.size
                guard size.width > 0, size.height > 0 else { continue }
                let warm = self.makeChatController(chatId: item.id, item: item, messageId: nil)
                await warm.preload(in: size)
                guard !Task.isCancelled, case .ready(self.accountId) = self.model.phase else {
                    warm.abandonPreload()
                    return
                }
                guard self.chatCache[item.id] == nil, self.requestedId != item.id else {
                    warm.abandonPreload()
                    continue
                }
                warm.stopObserving()
                self.rememberChat(warm)
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func open(chatId: Int, item: ChatListItem?, messageId: Int?) {
        onNavigate?()
        let isLocked = ChatLockPreferences.isLocked(accountId: accountId, chatId: chatId)
        if requestedId == chatId, let current = detailHost.currentChat, current.store.chatId == chatId {
            if isLocked { lockSession.recordActivity(accountId: accountId) }
            if let messageId { current.jump(to: messageId) }
            return
        }
        guard requestedId != chatId || requestedMessage != messageId else { return }
        let sessionUnlocked = lockSession.isUnlocked(accountId: accountId)
        let needsAuth = isLocked && openLockedChatId != chatId && !sessionUnlocked
        opening?.cancel()
        loadingChat?.stopObserving()
        loadingChat = nil
        requestedId = chatId
        requestedMessage = messageId
        if let current = detailHost.currentChat, current.store.chatId == chatId, !needsAuth {
            if isLocked { lockSession.recordActivity(accountId: accountId) }
            if let messageId { current.jump(to: messageId) }
            return
        }
        if !needsAuth {
            if isLocked { lockSession.recordActivity(accountId: accountId) }
            if let cached = chatCache[chatId] {
                let unread =
                    (item?.freshMessageCounter
                        ?? list.chatStore.rows.compactMap(\.chat).first(where: { $0.id == chatId })?.freshMessageCounter
                        ?? 0) > 0
                cached.prepareForReattach(hasUnread: unread && messageId == nil)
                rememberChat(cached)
                detailHost.setChat(cached)
                syncPrivacyCoverForVisibleChat()
                if let messageId { cached.jump(to: messageId) }
                return
            }
        }
        let authLockGeneration = lockSession.lockGeneration
        opening = Task { [weak self, detailHost] in
            guard let self else { return }
            var postAuthLockGeneration = authLockGeneration
            if needsAuth {
                do {
                    try await DeviceOwner.confirm(String(localized: "Unlock this chat"))
                } catch {
                    if !NSApp.isActive { MacPrivacyCover.show() }
                    guard !Task.isCancelled, self.requestedId == chatId else { return }
                    self.restoreSelectionAfterCancelledOpen(chatId: chatId)
                    return
                }
                if !NSApp.isActive { MacPrivacyCover.show() }
                guard !Task.isCancelled, self.requestedId == chatId,
                    case .ready(self.accountId) = self.model.phase,
                    self.lockSession.lockGeneration == authLockGeneration
                else {
                    if self.requestedId == chatId { self.restoreSelectionAfterCancelledOpen(chatId: chatId) }
                    return
                }
                self.lockSession.unlock(accountId: self.accountId)
                postAuthLockGeneration = self.lockSession.lockGeneration
            }
            let next = self.makeChatController(chatId: chatId, item: item, messageId: messageId)
            self.loadingChat = next
            await next.preload(in: detailHost.view.bounds.size)
            guard !Task.isCancelled, self.requestedId == chatId,
                case .ready(self.accountId) = self.model.phase
            else {
                next.abandonPreload()
                return
            }
            self.loadingChat = nil
            let lockedAfter = ChatLockPreferences.isLocked(accountId: self.accountId, chatId: chatId)
            let lockedNow = isLocked || lockedAfter
            // If a hard lock, session expiry, or remote lock arrived while preloading, abort instead of showing the chat.
            if lockedNow {
                let authorized: Bool
                if self.lockSession.timeout != .immediately {
                    authorized =
                        self.lockSession.lockGeneration == postAuthLockGeneration
                        && self.lockSession.recordActivity(accountId: self.accountId)
                        && !Task.isCancelled
                        && self.lockSession.lockGeneration == postAuthLockGeneration
                } else {
                    authorized =
                        !Task.isCancelled
                        && self.lockSession.lockGeneration == postAuthLockGeneration
                        && (needsAuth || self.openLockedChatId == chatId)
                }
                guard authorized else {
                    next.abandonPreload()
                    if self.requestedId == chatId { self.restoreSelectionAfterCancelledOpen(chatId: chatId) }
                    return
                }
                self.openLockedChatId = chatId
                MacPrivacyCover.clearOpenLockedChats()
                MacPrivacyCover.markLockedChatOpen(accountId: self.accountId, chatId: chatId)
                if !NSApp.isActive { MacPrivacyCover.show() }
            } else {
                self.openLockedChatId = nil
                MacPrivacyCover.clearOpenLockedChats()
                self.rememberChat(next)
            }
            self.updateLockButtonVisibility()
            detailHost.setChat(next)
        }
    }

    private func restoreSelectionAfterCancelledOpen(chatId: Int) {
        let previousId = detailHost.currentChat?.store.chatId
        requestedId = previousId
        requestedMessage = nil
        if let previousId {
            list.selectChat(id: previousId, notify: false)
        } else {
            list.clearSelection(ifChat: chatId)
        }
    }

    func coverChat(_ covered: Bool) {
        detailHost.currentChat?.setProfileVisible(covered)
    }

    func chatWasDeleted(_ id: Int) {
        chatCache.removeValue(forKey: id)?.abandonPreload()
        chatCacheOrder.removeAll { $0 == id }
        guard requestedId == id else { return }
        requestedId = nil
        requestedMessage = nil
        list.clearSelection(ifChat: id)
        detailHost.setChat(nil)
        syncPrivacyCoverForVisibleChat()
    }

    /// A 10 pt strip around the divider grabs the drag, with the resize cursor.
    override func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect,
        ofDividerAt dividerIndex: Int
    ) -> NSRect {
        drawnRect.insetBy(dx: -5, dy: 0)
    }

    func focusComposer() -> Bool {
        guard let chat = detailHost.currentChat, !chat.composer.isHiddenOrHasHiddenAncestor else { return false }
        chat.composer.focus()
        return true
    }

    private func handleRoute(_ route: PendingChat) {
        webxdcRouteTask?.cancel()
        guard let pending = route.webxdc else {
            open(chatId: route.chatId, messageId: route.messageId)
            return
        }
        webxdcRouteTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await resolvePendingWebxdc(pending, accountId: route.accountId, chatId: route.chatId)
            guard !Task.isCancelled, case .ready(self.accountId) = self.model.phase else { return }
            let initialMessageId: Int? =
                if let explicit = route.messageId {
                    explicit
                } else if case .scrollToMessage(let id) = resolved?.destination {
                    id
                } else {
                    nil
                }
            open(chatId: route.chatId, messageId: initialMessageId)
            if let openTask = self.opening, self.detailHost.currentChat?.store.chatId != route.chatId {
                await openTask.value
            }
            guard !Task.isCancelled, case .ready(self.accountId) = self.model.phase else { return }
            if ChatLockPreferences.isLocked(accountId: route.accountId, chatId: route.chatId) {
                guard self.detailHost.currentChat?.store.chatId == route.chatId,
                    self.openLockedChatId == route.chatId || self.lockSession.isUnlocked(accountId: route.accountId)
                else { return }
            }
            if let resolved, case .webApp(_, let href) = resolved.destination,
                resolved.message.downloadState != "Available",
                resolved.message.downloadState != "Failure",
                resolved.message.downloadState != "InProgress"
            {
                WebxdcStore.shared.attach(client: session.client, events: session.macEvents)
                WebxdcWindow.open(
                    session: session, accountId: route.accountId, message: resolved.message, href: href,
                    isOneToOneBotChat: resolved.isOneToOneBot,
                    onScrollToMessage: { [weak self] id in self?.open(chatId: route.chatId, messageId: id) })
            }
        }
    }

    private struct ResolvedPendingWebxdc {
        let message: ChatMessage
        let isOneToOneBot: Bool
        let destination: WebxdcOpenDestination
    }

    private func resolvePendingWebxdc(
        _ pending: PendingWebxdc, accountId: Int, chatId: Int
    ) async -> ResolvedPendingWebxdc? {
        guard let raw = try? await session.client.getMessage(accountId: accountId, messageId: pending.messageId) else {
            return nil
        }
        var target = raw
        var href = pending.href
        if raw.systemMessageType == "WebxdcInfoMessage" {
            if href == nil {
                href = try? await session.client.request("get_webxdc_href", [accountId, raw.id], as: String?.self)
            }
            guard let parentId = raw.parentId,
                let parent = try? await session.client.getMessage(accountId: accountId, messageId: parentId)
            else { return nil }
            target = parent
        }
        guard target.chatId == chatId, target.viewType == "Webxdc" else { return nil }
        let fullChat = try? await session.client.request(
            "get_full_chat_by_id", [accountId, chatId], as: ChatInfo.self)
        let isSingleChat = fullChat?.chatType == "Single"
        let isTwoMemberGroup =
            fullChat?.chatType == "Group" && fullChat?.isSelfTalk != true && fullChat?.isDeviceChat != true
            && (fullChat?.contactIds.map { $0.count == 2 && $0.contains(1) } ?? false)
        let isOneToOneBot: Bool
        if !target.isOutgoing, isSingleChat || isTwoMemberGroup,
            let sender = try? await session.client.request(
                "get_contact", [accountId, target.fromId], as: PeerContact.self)
        {
            isOneToOneBot = sender.isBot
        } else {
            isOneToOneBot = false
        }
        let destination = await WebxdcRouting.destination(
            for: target, accountId: accountId, href: href, isOneToOneBotChat: isOneToOneBot,
            isSingleChat: isSingleChat, client: session.client)
        return ResolvedPendingWebxdc(message: target, isOneToOneBot: isOneToOneBot, destination: destination)
    }

    isolated deinit {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        if let lockSessionLockToken { lockSession.removeLockObserver(lockSessionLockToken) }
        if let lockSessionStateToken { lockSession.removeStateObserver(lockSessionStateToken) }
        MacPrivacyCover.clearOpenLockedChats()
        if let eventToken { session.macEvents.unregister(eventToken) }
        opening?.cancel()
        prewarmTask?.cancel()
        switching?.cancel()
        webxdcRouteTask?.cancel()
        routeLoop?.cancel()
        profileAddressLoop?.cancel()
    }

    required init?(coder: NSCoder) { nil }

    func whenLoaded(_ handler: @escaping @MainActor () -> Void) { list.whenLoaded(handler) }
}

/// The sidebar card's edge separates the panes, so the divider takes no paint.
private final class CardSplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }
}

@MainActor
private final class DetailHostController: NSViewController {
    private var current: NSViewController?
    private var chatPane: NSViewController = EmptyChatViewController()
    var currentChat: ChatViewController? { current as? ChatViewController }
    var retainedChat: ChatViewController? { chatPane as? ChatViewController }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 660, height: 700))
        showChatPane()
    }

    func setChat(_ chat: ChatViewController?) {
        let previous = chatPane as? ChatViewController
        chatPane = chat ?? EmptyChatViewController()
        if current is SettingsDetailViewController {
            // A preload can finish after the user has left Chats. Bind it again when Chats is visible.
            chat?.abandonPreload()
            if chat == nil {
                previous?.abandonPreload()
            }
        } else {
            showChatPane()
        }
    }

    func showChatPane() { show(chatPane) }

    func show(_ next: NSViewController) {
        _ = view
        guard current !== next else { return }
        addChild(next)
        next.view.frame = view.bounds
        next.view.autoresizingMask = [.width, .height]
        next.view.layoutSubtreeIfNeeded()
        view.addSubview(next.view)
        current?.view.removeFromSuperview()
        current?.removeFromParent()
        current = next
    }
}

/// The chat pane before a chat is open.
@MainActor
final class EmptyChatViewController: NSViewController {
    override func loadView() {
        let label = NSTextField(labelWithString: String(localized: "Select a chat to start messaging"))
        label.font = MacTypography.body
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        self.view = view
    }
}
