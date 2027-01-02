import AppKit
import Chatmail
import Quartz

@MainActor
final class ChatViewController: NSViewController, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    let locations: ChatLocations
    let store: ChatStore
    let item: ChatListItem?
    let session: CoreSession
    private let initialMessage: Int?
    weak var messageMenu: ChatMessageMenuView?
    var deleteOptionsTask: Task<Void, Never>?
    var recipientTask: Task<Void, Never>?
    private var eventToken: UUID?
    private var loop: ObservationLoop?
    var presenceLoop: ObservationLoop?
    var presenceObservers: [NSObjectProtocol] = []
    var workspaceObservers: [NSObjectProtocol] = []
    var distributedObservers: [NSObjectProtocol] = []
    var isScreenLocked = false
    var isDisplayAsleep = false
    var lastPresenceSyncKey: PresenceSyncKey?
    var incomingChecks: [UUID: Task<Void, Never>] = [:]
    private var memberIds: [Int]?
    private var membersTask: Task<Void, Never>?
    private var mentionsTask: Task<Void, Never>?
    var botContacts: [PeerContact] = []
    var botContactsKey: String?
    var botContactsTask: Task<Void, Never>?
    var botConfigDiscoverTask: Task<Void, Never>?
    var lastBotConfigDiscoverKey: String?
    var lastBotCommandsKey: String?
    private let activity: ChatActivity
    private let activityChat: ChatActivity.Chat
    private var pendingIncoming: [Int] = []
    private let incomingLoader = Coalescer()
    private var shown = false
    private(set) var justPreloaded = false
    private var previewFiles: [ChatPreviewItem] = []
    private var previewIndex = 0
    private var embeddedPreview: ChatQuickLookView?
    private var viewOncePromptMessageId: Int?
    let header = ChatHeaderView()
    let pinnedBar = ChatPinnedBar()
    private let readError = NSTextField(labelWithString: "")
    private lazy var retry = NSButton(title: String(localized: "Retry"), target: self, action: #selector(retryRead))
    let history: ChatHistoryView
    let confirmation = ChatConfirmationView()
    var onDeleted: ((Int) -> Void)?
    /// Opens another chat of this profile, such as a sticker bot's.
    var onOpenChat: ((Int) -> Void)?
    private var stickerLookup: Task<Void, Never>?
    let composer: ChatComposerView
    private let search: ChatSearchBar
    var onCall: ((Bool) -> Void)? { didSet { header.onCall = onCall } }
    var onBotConfig: (() -> Void)? { didSet { header.onBotConfig = onBotConfig } }
    var onShowInfo: (() -> Void)? { didSet { header.onShowInfo = onShowInfo } }
    var isChatActiveForPresence: Bool {
        guard shown, !view.isHidden, let window = view.window else { return false }
        return window.occlusionState.contains(.visible) && !NSApp.isHidden && !isScreenLocked && !isDisplayAsleep
    }
    var onOpenProfile: ((Int) -> Void)?
    /// The profiles the forward sheet offers.
    var profiles: () -> [Profile] = { [] }
    var selfName: () -> String? {
        get { history.selfName }
        set { history.selfName = newValue }
    }

    init(session: CoreSession, accountId: Int, chatId: Int, item: ChatListItem?, messageId: Int?) {
        WebxdcStore.shared.attach(client: session.client, events: session.macEvents)
        BotRuntimeRegistry.shared.attach(client: session.client, events: session.macEvents)
        self.session = session
        activity = MacNavigationEvents.current(session)?.activity ?? ChatActivity()
        activityChat = ChatActivity.Chat(account: accountId, id: chatId)
        self.item = item
        initialMessage = messageId
        store = ChatStore(client: session.client, accountId: accountId, chatId: chatId, including: messageId)
        search = ChatSearchBar(client: session.client, store: store)
        locations = ChatLocations(client: session.client, accountId: accountId, chatId: chatId)
        history = ChatHistoryView(store: store)
        history.locations = locations
        composer = ChatComposerView(store: store)
        super.init(nibName: nil, bundle: nil)
        attachPresence()
    }

    private func observeEvents() {
        guard eventToken == nil else { return }
        locations.reload()
        eventToken = session.macEvents.register { [weak self] event in
            if let self, event.kind == .incomingMsg, event.contextId == self.store.accountId, event.chatId == self.store.chatId,
                let id = event.msgId
            {
                self.handleIncomingMessage(id)
                self.pendingIncoming.append(id)
                self.loadIncomingMentions()
            }
            if let self,
                (event.contextId == store.accountId && event.kind == .unknown("ContactsChanged")) || event.kind == .overflow
            {
                self.refreshMentions(force: true)
            }
            if let self, event.contextId == self.store.accountId, event.chatId == self.store.chatId,
                event.kind == .unknown("ChatEphemeralTimerModified")
            {
                self.syncPresenceChannels(force: true)
            }
            self?.locations.handle(event)
            self?.store.handle(event)
            self?.search.handle(event)
        }
    }

    func stopObserving() {
        justPreloaded = false
        if let eventToken { session.macEvents.unregister(eventToken) }
        eventToken = nil
        membersTask?.cancel()
        mentionsTask?.cancel()
        stickerLookup?.cancel()
        botContactsTask?.cancel()
        botConfigDiscoverTask?.cancel()
        memberIds = nil
    }

    private func refreshMentions(force: Bool = false) {
        let ids = store.chat?.chatType == "Group" ? store.chat?.contactIds ?? [] : nil
        guard force || memberIds != ids else { return }
        memberIds = ids
        membersTask?.cancel()
        guard let ids else { composer.mentions = MentionRoster(); return }
        if !force, !store.members.isEmpty, Set(store.members.map(\.id)) == Set(ids) {
            let ownName = selfName()
            composer.mentions = MentionRoster(
                members: store.members.map { MentionRoster.Member($0, name: $0.id == 1 ? ownName : nil) })
            loadIncomingMentions()
            return
        }
        membersTask = Task { [weak self, client = session.client, store] in
            guard let contacts = try? await client.chatMembers(accountId: store.accountId, chatId: store.chatId),
                !Task.isCancelled, let self, memberIds == ids
            else { return }
            let ownName = selfName()
            composer.mentions = MentionRoster(
                members: contacts.map { MentionRoster.Member($0, name: $0.id == 1 ? ownName : nil) })
            loadIncomingMentions()
        }
    }

    private func loadIncomingMentions() {
        guard !pendingIncoming.isEmpty else { return }
        if let chat = store.chat, chat.chatType != "Group" { pendingIncoming.removeAll(); return }
        guard !composer.mentions.members.isEmpty else { return }
        incomingLoader.run { [weak self] in
            guard let self, let registration = eventToken else { return }
            let ids = pendingIncoming
            guard !ids.isEmpty else { return }
            do {
                for start in stride(from: 0, to: ids.count, by: 64) {
                    let batch = Array(ids[start..<min(start + 64, ids.count)])
                    let found = try await MessageSearch.messages(session.client, accountId: store.accountId, ids: batch)
                    guard eventToken == registration, pendingIncoming.starts(with: batch) else { return }
                    recordMentions(found)
                    pendingIncoming.removeFirst(batch.count)
                }
            } catch {
                // Keep the remaining arrivals for the next update.
            }
        }
    }

    private func recordMentions(_ messages: [ChatMessage]) {
        let ids = messages.filter {
            !$0.isOutgoing && composer.mentions.spans(in: $0.text).contains { $0.contactId == 1 }
        }.map(\.id)
        activity.add(ids, kind: .mention, in: activityChat)
    }

    private func prepareMentions() async {
        guard store.chat?.chatType == "Group" else { return }
        refreshMentions()
        await membersTask?.value
        guard !Task.isCancelled, !composer.mentions.members.isEmpty, let count = store.chat?.freshMessageCounter, count > 0 else {
            return
        }
        let fresh = store.messages.filter { !$0.isOutgoing && $0.state == 10 }
        if fresh.count >= count { recordMentions(fresh); return }
        do {
            // Newest first: unread messages are the newest, so the lookup ends at the first read incoming match.
            let ids = try await MessageSearch.ids(session.client, accountId: store.accountId, query: "@", chatId: store.chatId)
            var rest = ids[...]
            var unread: [ChatMessage] = []
            while !rest.isEmpty, unread.count < count {
                let batch = rest.prefix(64)
                let found = try await MessageSearch.messages(session.client, accountId: store.accountId, ids: Array(batch))
                guard !Task.isCancelled else { return }
                unread += found.filter { $0.state == 10 }
                if found.contains(where: { !$0.isOutgoing && $0.state != 10 }) { break }
                rest = rest.dropFirst(batch.count)
            }
            recordMentions(unread.reversed())
        } catch {
            if !Task.isCancelled { recordMentions(fresh) }
        }
    }

    func abandonPreload() {
        stopObserving()
        // A preloaded controller was never shown; avoid tearing down an active controller's shared presence channel.
        stopPresenceObservation(leaveChannel: shown)
        composer.leave(publishIdle: shown)
    }

    required init?(coder: NSCoder) { nil }

    /// Resets transient animation/unread state before reattaching a cached chat controller.
    func prepareForReattach(hasUnread: Bool) {
        if hasUnread { store.resetUnreadBoundary() }
        history.prepareForReattach(hasUnread: hasUnread)
    }

    func preload(in size: CGSize) async {
        observeEvents()
        store.opensAtFirstUnread = initialMessage == nil
        async let wallpapers: Void = AppearanceStore.shared.prepareWallpapers()
        await ChatPreload.load(store, timeout: Snapshot.isEnabled ? .seconds(5) : .milliseconds(80))
        await wallpapers
        guard !Task.isCancelled else { return }
        view.frame = CGRect(origin: .zero, size: size)
        // Lay out the pane before binding history so the first measurement uses the real width instead of 640 pt.
        view.layoutSubtreeIfNeeded()
        composer.bind()
        history.onAccent = { [weak self] in
            self?.header.setAccent($0)
            self?.composer.setAccent($0)
            self?.pinnedBar.setAccent($0)
        }
        history.onOpenInfo = { [weak self] in self?.onShowInfo?() }
        header.onHeightChange = { [weak self] in self?.view.needsLayout = true }
        history.onType = { [weak composer] in
            composer?.isHiddenOrHasHiddenAncestor == false && composer?.typeFromHistory($0) == true
        }
        history.onAction = { [weak self] in self?.activate($0, $1) }
        history.onReply = { [weak composer] in composer?.reply($0) }
        history.onEscapeFocus = { [weak self] in self?.returnFocusFromAskCard() }
        history.composerField = { [weak composer] in composer?.fieldInWindow }
        history.contextMenu = { [weak self] in self?.showMessageMenu(for: $0, link: $1, at: $2) }
        history.bind()
        await history.prepareWallpaper()
        guard !Task.isCancelled else { return }
        mentionsTask = Task { [weak self] in await self?.prepareMentions() }
        loop = ObservationLoop { [weak self] in self?.apply() }
        view.layoutSubtreeIfNeeded()
        if let initialMessage { history.jump(to: initialMessage) }
        justPreloaded = true
    }

    override func loadView() {
        let pane = ChatPaneView(frame: CGRect(x: 0, y: 0, width: 660, height: 700), history: history, composer: composer)
        pane.wantsLayer = true
        let bar = pane.selectionBar
        history.selectionChanged = { [weak self, weak bar] count in
            self?.deleteOptionsTask?.cancel()
            self?.recipientTask?.cancel()
            bar?.show(count: count)
            if count > 0, let self { view.window?.makeFirstResponder(view) }
        }
        bar.cancel = { [weak self] in
            guard let self else { return }
            history.cancelSelection()
            view.layoutSubtreeIfNeeded()
            composer.focus()
        }
        bar.copyMessages = { [weak self] in
            guard let self else { return }
            let cleans = UserDefaults.standard.bool(forKey: PastedLinkCleaner.receivedKey)
            let text = history.selectedMessages.map {
                let displayed = PastedLinkCleaner.cleanedReceived($0, enabled: cleans) ?? $0.text
                return displayed.isEmpty ? $0.fileName ?? $0.viewType : MessageMarkup.plainText(displayed)
            }.joined(separator: "\n")
            SystemActions.copy(text)
            history.cancelSelection()
        }
        bar.forward = { [weak self] in
            guard let self else { return }
            let forwardable = history.selectedMessages.filter { !$0.isViewOnce }
            guard !forwardable.isEmpty else { return }
            chooseRecipient(for: forwardable)
        }
        bar.delete = { [weak self] in
            guard let self else { return }
            confirmDelete(history.selectedMessages)
        }
        history.activityButtons.bind(
            activity: activity, chat: activityChat, visible: { [weak history] in history?.seenIds ?? [] },
            jump: { [weak history] in history?.jump(to: $0) })
        pane.find = { [weak self] in self?.findInChat() }
        header.makeMenu = { [weak self] in self?.chatOptionsMenu() }
        confirmation.onDismiss = { [weak self] in
            guard let self else { return }
            view.layoutSubtreeIfNeeded()
            if shown { composer.focus() }
        }
        header.onFind = { [weak self] in self?.findInChat() }
        header.onBotConfig = { [weak self] in self?.openBotConfigSheet() }
        composer.onOpenBotConfig = { [weak self] in self?.openBotConfigSheet() }
        pinnedBar.onJump = { [weak history] in history?.jump(to: $0) }
        pinnedBar.onUnpin = { [store] message in Task { await store.setPinned(message, false) } }
        search.onQuery = { [weak history] in history?.highlight($0, selection: $1) }
        search.onJump = { [weak history] in history?.jump(to: $0) }
        search.onClose = { [weak composer] in composer?.focus() }
        composer.onEscape = { [weak self] in
            guard let self, !self.search.isHidden else { return false }
            self.search.hide()
            return true
        }
        readError.font = MacTypography.chatListDate
        readError.textColor = .secondaryLabelColor
        readError.lineBreakMode = .byTruncatingTail
        readError.isHidden = true
        retry.isHidden = true
        retry.bezelStyle = .accessoryBarAction
        // The header, composer and bars float over the history, which scrolls underneath them.
        for child in [history, pinnedBar, header, search, composer, composer.autocomplete, readError, retry, confirmation, bar] {
            pane.addSubview(child)
        }
        pane.arrange = { [weak self] in self?.arrange($0) }
        pane.acceptsFiles = { [weak self] in
            self?.view.isHidden == false && self?.history.isSelectingMessages == false && self?.confirmation.isHidden == true
                && self?.store.chat?.canSend == true && self?.composer.buffer?.edit == nil
        }
        composer.onShareLocation = { [weak self] in self?.shareLocation() }
        composer.onResize = { [weak pane] in pane?.needsLayout = true }
        composer.onJump = { [weak self] in self?.jump(to: $0) }
        composer.onSend = { [weak self] in
            guard let self else { return }
            self.search.closeSearch(restoresFocus: false)
            self.history.jumpToLatest()
            if ChatLockPreferences.isLocked(accountId: self.store.accountId, chatId: self.store.chatId) {
                MacChatLockSession.shared.recordActivity(accountId: self.store.accountId)
            }
        }
        history.player.onError = { [weak composer] in composer?.showVoiceError($0) }
        composer.stopPlayback = { [weak history] in history?.player.stop() }
        view = pane
    }

    private func arrange(_ pane: ChatPaneView) {
        let bounds = pane.bounds
        let headerHeight = header.preferredHeight
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
        let searchHeight: CGFloat = search.isHidden ? 0 : 48
        search.frame = CGRect(x: 0, y: headerHeight, width: bounds.width, height: searchHeight)
        let pinTop = headerHeight + searchHeight
        pinnedBar.frame = CGRect(x: 12, y: pinTop, width: max(0, bounds.width - 24), height: ChatPinnedBar.height)
        let errorTop = pinTop + (store.pinned.isEmpty ? 0 : ChatPinnedBar.height + 8)
        let historyTop = errorTop + (readError.isHidden ? 0 : 32)
        retry.frame = CGRect(x: bounds.width - 68, y: errorTop + 4, width: 58, height: 24)
        readError.frame = CGRect(x: 12, y: errorTop + 8, width: max(1, retry.frame.minX - 20), height: 17)
        pane.layoutHistory(top: historyTop, confirmation: confirmation)
    }

    func setProfileVisible(_ visible: Bool) {
        view.isHidden = visible
        updateVisibility()
        if visible {
            leavePresence()
        } else if isChatActiveForPresence {
            syncPresenceChannels(force: true)
        }
    }

    func findInChat() {
        if embeddedPreview != nil { dismissPreview() }
        search.show()
    }
    func jump(to id: Int) { history.jump(to: id) }

    @objc private func retryRead() { store.retryRead() }

    private func apply() {
        let error = store.historyReadError ?? store.draftReadError
        readError.stringValue = error ?? ""
        readError.toolTip = error
        readError.isHidden = error == nil
        retry.isHidden = error == nil
        view.needsLayout = true
        history.markEditing(composer.buffer?.edit?.id)
        refreshMentions()
        applyPresenceHeader()
        syncPresenceChannels()
        updateBotConfigAndCommands()
        pinnedBar.show(store.pinned)
    }

    private func activate(_ message: ChatMessage, _ action: ChatRowAction) {
        switch action {
        case .reveal: history.reveal(message.id)
        case .react(let emoji): react(to: message, with: emoji)
        case .quote(let id): history.jump(to: id)
        case .download: Task { await store.download(message) }
        case .botConfig: openBotConfigSheet(messageId: message.id)
        case .webxdc:
            guard !isPendingNativeAskCard(message) else { return }
            guard StickerPackInstall.isPack(message.fileName) else {
                WebxdcWindow.open(
                    session: session, accountId: store.accountId, message: message,
                    isOneToOneBotChat: store.isOneToOneBotChat,
                    onScrollToMessage: { [weak self] in self?.history.jump(to: $0) })
                return
            }
            // A pack still being checked waits for its preview rather than opening the gallery app for a moment.
            switch StickerPackInstall.shared.state(accountId: store.accountId, messageId: message.id) {
            case nil:
                // Not read yet, or the last read failed: read it now, and open the app if it still can't be read.
                stickerLookup?.cancel()
                stickerLookup = Task { [weak self, session, accountId = store.accountId] in
                    let install = StickerPackInstall.shared
                    await install.load(
                        accountId: accountId, chatId: message.chatId, messageId: message.id, file: message.file, library: .shared)
                    guard !Task.isCancelled, let self else { return }
                    switch install.state(accountId: accountId, messageId: message.id) {
                    case nil, .failed: WebxdcWindow.open(session: session, accountId: accountId, message: message)
                    default: presentStickerPack(.packMessage(message))
                    }
                }
            case .failed: WebxdcWindow.open(session: session, accountId: store.accountId, message: message)
            default: presentStickerPack(.packMessage(message))
            }
        case .voice:
            if !composer.hasVoiceSession, let path = message.file { history.player.toggle(path, messageID: message.id) }
        case .voiceSpeed: history.player.cycleSpeed()
        case .transcribe:
            if let file = message.file {
                VoiceTranscripts.shared.toggle(.init(file: URL(fileURLWithPath: file), messageID: message.id))
            }
        case .call: onCall?(store.calls[message.id]?.hasVideo ?? false)
        case .senderProfile:
            guard message.fromId > 9 else { return }
            Task { [weak self, session, accountId = store.accountId] in
                guard
                    let privateChatId = try? await session.client.request(
                        "create_chat_by_contact_id", [accountId, message.fromId], as: Int.self),
                    !Task.isCancelled, let self
                else { return }
                self.onOpenProfile?(privateChatId)
            }
        case .location: presentAsSheet(ChatLocationMapController(locations: locations, focus: message, store: store))
        case .liveStatusSettings: onShowInfo?()
        case .media:
            if BubbleContentKind(message) == .sticker {
                openStickerPack(message)
            } else {
                handleMediaTap(message)
            }
        case .url(let url):
            switch MessageTextAction(url) {
            case .copy(let text): SystemActions.copy(text)
            case .confirm(let target):
                guard MessageLinks.isAllowedExternal(target), let window = view.window else { return }
                let alert = NSAlert()
                alert.messageText = String(localized: "Open Link?")
                alert.informativeText = target.absoluteString
                alert.addButton(withTitle: String(localized: "Open"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                alert.beginSheetModal(for: window) { answer in
                    if answer == .alertFirstButtonReturn { SystemActions.open(target) }
                }
            // shortcut: the Mac draws no mention or command links yet; add their routes when it does.
            case .mention, .command: break
            case nil:
                if MessageLinks.isAllowedExternal(url) { SystemActions.open(url) }
            }
        }
    }

    /// Opens a sticker's pack: the one holding it, its pack message, its bot, or a pack to keep it in.
    func openStickerPack(_ message: ChatMessage) {
        guard message.file != nil else { return }
        stickerLookup?.cancel()
        stickerLookup = Task { [weak self, session, accountId = store.accountId] in
            let origin = await StickerOrigin.resolve(
                message, accountId: accountId, client: session.client, library: .shared)
            guard !Task.isCancelled, let self, self.view.window != nil else { return }
            let content: StickerPackSheetController.Content
            switch origin {
            case .owned(let pack): content = .owned(pack)
            case .packMessage(let found): content = .packMessage(found)
            case .bot(let ref, let invite, let packTitle, let chat):
                content = .bot(.init(message: message, ref: ref, invite: invite, packTitle: packTitle, chat: chat))
            case .named(let pack): content = .named(message, pack: pack)
            case .unknown: return self.chooseStickerPack(for: message)
            }
            self.presentStickerPack(content)
        }
    }

    private func presentStickerPack(_ content: StickerPackSheetController.Content) {
        guard presentedViewControllers?.isEmpty != false else { return }
        presentAsSheet(
            StickerPackSheetController(
                session: session, accountId: store.accountId, content: content,
                send: { [weak self] url, name in self?.composer.sendSticker(url, fileName: name) },
                openChat: { [weak self] chatId in self?.onOpenChat?(chatId) }))
    }

    /// Keeps a sticker that names no pack in one the user picks or names.
    private func chooseStickerPack(for message: ChatMessage) {
        guard let file = message.file, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Add to Stickers")
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
        field.placeholderString = String(localized: "Pack name")
        field.addItems(withObjectValues: StickerLibrary.shared.packs.map(\.name))
        field.completes = true
        if let first = StickerLibrary.shared.packs.first?.name { field.stringValue = first }
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Add"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let pack = Sticker.sanitizedPack(field.stringValue) else { return }
            Task { [weak self] in
                do {
                    if try await StickerLibrary.shared.add(file: file, to: pack) == false {
                        self?.showStickerError(String(localized: "This sticker is already in \(pack)."))
                    }
                } catch {
                    self?.showStickerError(error.localizedDescription)
                }
            }
        }
    }

    private func showStickerError(_ text: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Stickers")
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }

    private func handleMediaTap(_ message: ChatMessage) {
        let isSelfTalk = store.chat?.isSelfTalk == true
        switch message.mediaConcealment {
        case .none:
            preview(message)
        case .spoiler:
            if MacMediaSpoilerState.shared.isRevealed(accountId: store.accountId, messageId: message.id) {
                preview(message)
            } else {
                MacMediaSpoilerState.shared.reveal(accountId: store.accountId, messageId: message.id)
                history.refreshMediaCovers()
            }
        case .viewOnce:
            guard !MediaSpoiler.isLockedOutgoing(message, isSelfTalk: isSelfTalk),
                !MacMediaSpoilerState.shared.isViewed(accountId: store.accountId, messageId: message.id),
                store.chat?.isContactRequest != true
            else { return }
            requestViewOnceOpen(message)
        }
    }

    private func requestViewOnceOpen(_ message: ChatMessage) {
        guard viewOncePromptMessageId == nil else { return }
        viewOncePromptMessageId = message.id
        let accountId = store.accountId
        let isSelfTalk = store.chat?.isSelfTalk == true
        Task { [weak self] in
            let authorized = await MacMediaSpoilerState.shared.requestReveal(
                message, accountId: accountId, isSelfTalk: isSelfTalk)
            guard let self else { return }
            guard authorized, self.store.accountId == accountId, self.store.chat?.isContactRequest != true,
                let window = self.view.window
            else {
                self.viewOncePromptMessageId = nil
                return
            }
            let alert = NSAlert()
            alert.messageText = String(localized: "View Once")
            alert.informativeText = String(
                localized: "You can only view this media once. After closing it, it will be deleted from this device.")
            alert.addButton(withTitle: String(localized: "View"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] answer in
                self?.viewOncePromptMessageId = nil
                guard answer == .alertFirstButtonReturn else { return }
                self?.presentViewOncePreview(message)
            }
        }
    }

    private func presentViewOncePreview(_ message: ChatMessage) {
        guard let item = ChatPreviewItem(message), let window = view.window else { return }
        guard !MacMediaSpoilerState.shared.isViewed(accountId: store.accountId, messageId: message.id) else { return }
        MacMediaSpoilerState.shared.markViewed(accountId: store.accountId, messageId: message.id)
        ViewOnceReaper.shared.beginViewing(accountId: store.accountId, messageId: message.id)
        history.refreshMediaCovers()
        dismissPreview()
        let host = window.contentView ?? view
        let preview = ChatQuickLookView(files: [item], index: 0, isViewOnce: true)
        preview.frame = host.bounds
        preview.autoresizingMask = [.width, .height]
        preview.onClose = { [weak self] in
            self?.dismissPreview()
            self?.composer.focus()
        }
        preview.onViewOnceDismiss = { [store] in
            Task { await store.consumeViewOnce(message) }
        }
        embeddedPreview = preview
        host.addSubview(preview)
        window.makeFirstResponder(preview)
        preview.openPreview()
    }

    private func preview(_ message: ChatMessage) {
        let isSelfTalk = store.chat?.isSelfTalk == true
        guard !message.isViewOnce,
            MacMediaSpoilerState.shared.allowsDirectMediaAccess(
                for: message, accountId: store.accountId, isSelfTalk: isSelfTalk)
        else { return }
        guard let item = ChatPreviewItem(message), let window = view.window else { return }
        let visible = MacMediaSpoilerState.shared.visibleViewerMessages(from: store.messages, accountId: store.accountId)
        previewFiles = message.isViewerMedia ? visible.filter(\.isViewerMedia).compactMap(ChatPreviewItem.init) : [item]
        if !previewFiles.contains(where: { $0.messageId == item.messageId }) { previewFiles.append(item) }
        previewIndex = previewFiles.firstIndex(where: { $0.messageId == message.id }) ?? 0
        window.makeFirstResponder(view)
        if !message.isViewerMedia, window.isMainWindow, !Snapshot.isEnabled, let panel = QLPreviewPanel.shared() {
            panel.updateController()
            if panel.currentController as AnyObject? === self {
                panel.makeKeyAndOrderFront(nil)
                showPreviewItem(in: panel)
                return
            }
        }
        let host = window.contentView ?? view
        let preview = ChatQuickLookView(files: previewFiles, index: previewIndex)
        preview.frame = host.bounds
        preview.autoresizingMask = [.width, .height]
        preview.onClose = { [weak self] in
            self?.dismissPreview(); self?.composer.focus()
        }
        preview.sourceFrame = { [weak history] in history?.mediaFrame(for: $0) ?? .zero }
        preview.onShowInChat = { [weak history] in history?.jump(to: $0) }
        preview.onDelete = { [weak self] message in
            guard let self else { return }
            confirmDelete([message])
        }
        embeddedPreview = preview
        host.addSubview(preview)
        window.makeFirstResponder(preview)
        preview.openPreview()
        if message.isViewerMedia, store.hasOlder || store.hasNewer {
            preview.loadGallery(client: session.client, accountId: store.accountId, chatId: store.chatId)
        }
    }

    private func showPreviewItem(in panel: QLPreviewPanel) {
        panel.reloadData()
        panel.currentPreviewItemIndex = previewIndex
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { !previewFiles.isEmpty }
    }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
            showPreviewItem(in: panel)
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil; panel.delegate = nil
        }
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewFiles.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard previewFiles.indices.contains(index) else { return nil }
        return previewFiles[index]
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let item = item as? ChatPreviewItem else { return .zero }
        return history.mediaFrame(for: item.messageId)
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard !previewFiles.isEmpty else { return false }
        let offset: Int
        if event.type == .keyDown, [123, 124].contains(event.keyCode) {
            offset = event.keyCode == 123 ? -1 : 1
        } else if event.type == .leftMouseUp, let area = panel.contentView,
            let edge = ChatQuickLookView.edgeOffset(at: area.convert(event.locationInWindow, from: nil), in: area.bounds)
        {
            offset = edge
        } else {
            return false
        }
        panel.currentPreviewItemIndex = min(previewFiles.count - 1, max(0, panel.currentPreviewItemIndex + offset))
        return true
    }

    private func dismissPreview() {
        embeddedPreview?.closePreview()
        embeddedPreview = nil
        defer { previewFiles.removeAll() }
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
            panel.currentController as AnyObject? === self
        else { return }
        panel.orderOut(nil)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        shown = true
        activity.clear(activityChat)
        composer.bind()
        observeEvents()
        startPresenceObservation()
        syncPresenceChannels()
        refreshMentions()
        if view.window?.isKeyWindow == true { composer.focus() }
        if let window = view.window {
            for name in [
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
            ] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
            }
        }
        updateVisibility()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        shown = false
        messageMenu?.dismiss(animated: false)
        confirmation.dismiss()
        history.player.stop()
        deleteOptionsTask?.cancel()
        recipientTask?.cancel()
        search.closeSearch(restoresFocus: false)
        stopObserving()
        stopPresenceObservation()
        composer.leave()
        dismissPreview()
        NotificationCenter.default.removeObserver(self)
        updateVisibility()
    }

    @objc private func windowChanged(_ note: Notification) {
        if note.name == NSWindow.didChangeOcclusionStateNotification {
            if isChatActiveForPresence {
                syncPresenceChannels(force: true)
            } else {
                leavePresence()
            }
            return
        }
        if note.name == NSWindow.willCloseNotification || note.name == NSWindow.didResignKeyNotification {
            store.isVisible = false
            saveDraft()
            if note.name == NSWindow.willCloseNotification {
                dismissPreview()
                leavePresence()
            }
        } else {
            updateVisibility()
            if isChatActiveForPresence { syncPresenceChannels() }
        }
    }

    private func updateVisibility() {
        let visible = shown && !view.isHidden && view.window?.isKeyWindow == true
        guard store.isVisible != visible else { return }
        store.isVisible = visible
        if visible {
            if justPreloaded {
                justPreloaded = false
                if store.chat != nil { store.markVisibleRead() }
            } else {
                store.reload()
            }
        }
    }

    func saveDraft() { composer.buffer?.save() }

    isolated deinit {
        membersTask?.cancel()
        mentionsTask?.cancel()
        stickerLookup?.cancel()
        for task in incomingChecks.values { task.cancel() }
        botContactsTask?.cancel()
        botConfigDiscoverTask?.cancel()
        if let eventToken { session.macEvents.unregister(eventToken) }
        loop?.cancel()
        presenceLoop?.cancel()
        for observer in presenceObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        NotificationCenter.default.removeObserver(self)
    }
}
