import AppKit
import Chatmail

/// Native AppKit sheet for `webxdc-native` `bot-config` v1:
/// Muse profile header + 4 tabs (Identity, Routines, Permissions, Settings), document reader/editor,
/// routine detail/editor/deletion, permission revoke, and searchable timezone picker.
@MainActor
final class BotConfigSheetController: NSViewController {
    private enum Tab: Int, CaseIterable {
        case identity
        case routines
        case permissions
        case settings

        var symbolName: String {
            switch self {
            case .identity: "sparkles"
            case .routines: "clock.arrow.circlepath"
            case .permissions: "checkmark.shield"
            case .settings: "gearshape"
            }
        }

        var title: String {
            switch self {
            case .identity: String(localized: "Identity")
            case .routines: String(localized: "Routines")
            case .permissions: String(localized: "Permissions")
            case .settings: String(localized: "Settings")
            }
        }
    }

    private enum Route: Equatable {
        case root
        case document(String)
        case routine(String)
    }

    private enum ConfigRequestState: Equatable {
        case idle
        case requesting
        case timedOut
        case failed
    }

    private struct PendingRevokePermission {
        let id: String
        let label: String
        let isLegacySetting: Bool
        let messageId: Int
    }

    private struct DocumentSaveAttempt: Equatable {
        let sentSeq: Int
        let baseRev: String
        let submittedContent: String
    }

    private enum RoutineDetailLoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    private let chatStore: ChatStore
    private let item: ChatListItem?
    private let initialMessageId: Int?

    private var configStore: BotConfigStore { BotConfigStore.shared }
    private var accountId: Int { chatStore.accountId }
    private var chatId: Int { chatStore.chatId }

    private var route: Route = .root
    private var selectedTab: Tab = .identity
    private var isDiscovering = true
    private var requestState: ConfigRequestState = .idle
    private var requestTimeoutTask: Task<Void, Never>?
    private var discoverTask: Task<Void, Never>?
    private var cachedSnapshot: BotConfigSnapshot?
    private var cachedMessageId: Int?
    private var overrideMessageId: Int?
    private var copiedCommandId: String?
    private var copyClearTask: Task<Void, Never>?
    private var loop: ObservationLoop?

    // Document editor state
    private var isEditingDoc = false
    private var docDraft = ""
    private var docInitialContent = ""
    private var docBaseRev = ""
    private var docSaveAttempt: DocumentSaveAttempt?
    private var docSaveError: String?
    private var lastObservedSeq = 0
    private var lastObservedDocError: String?

    // Routine detail state
    private var detailLoadState: RoutineDetailLoadState = .idle
    private var cachedRoutineDetail: BotConfigRoutineDetail?
    private var routineWaitingDelete = false
    private var routineDeleteError: String?
    private var routineRunFeedback: String?
    private var lastObservedDetailError: String?
    private var lastObservedRoutineError: String?

    // Top bar chrome
    private let topBar = NSView()
    private let topBarSeparator = NSBox()
    private let leadingButton = NSButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingButton = NSButton()
    private let trailingSpinner = NSProgressIndicator()
    private let contentHost = NSView()

    // Scrollable content container
    private let scrollView = NSScrollView()
    private let documentContainer = FlippedView()
    private let contentStack = NSStackView()

    // Document editor view (retained while editing to avoid cursor loss on unrelated store refreshes)
    private var activeEditorView: BotConfigDocumentEditorView?
    private var activeEditorDocId: String?

    static func present(
        from presenter: NSViewController,
        store: ChatStore,
        item: ChatListItem? = nil,
        messageId: Int? = nil
    ) {
        guard presenter.presentedViewControllers?.contains(where: { $0 is BotConfigSheetController }) != true else { return }
        let controller = BotConfigSheetController(store: store, item: item, messageId: messageId)
        presenter.presentAsSheet(controller)
    }

    init(store: ChatStore, item: ChatListItem?, messageId: Int?) {
        self.chatStore = store
        self.item = item
        self.initialMessageId = messageId
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 500, height: 640)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        loop?.cancel()
        requestTimeoutTask?.cancel()
        discoverTask?.cancel()
        copyClearTask?.cancel()
    }

    // MARK: - Derived State

    private var activeMessageId: Int? {
        overrideMessageId ?? initialMessageId ?? configStore.latestMessageId(accountId: accountId, chatId: chatId)
    }

    private var liveReduced: BotConfigReducedState? {
        guard let activeMessageId else { return nil }
        return configStore.state(accountId: accountId, messageId: activeMessageId)
    }

    private var displayMessageId: Int? {
        activeMessageId ?? cachedMessageId
    }

    private var displaySnapshot: BotConfigSnapshot? {
        if let live = liveReduced?.snapshot { return live }
        if let cachedMessageId, let cachedLive = configStore.state(accountId: accountId, messageId: cachedMessageId)?.snapshot {
            return cachedLive
        }
        return cachedSnapshot
    }

    private var botDisplayName: String {
        if let name = chatStore.chat?.name, !name.isEmpty { return name }
        if let name = item?.name, !name.isEmpty { return name }
        if let title = displaySnapshot?.title {
            return fallbackDisplayName(from: title)
        }
        return String(localized: "Bot settings")
    }

    private func fallbackDisplayName(from title: String) -> String {
        let suffixes = [" settings", " Settings", " configuració", " Configuració"]
        for suffix in suffixes where title.hasSuffix(suffix) {
            let trimmed = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return title
    }

    private func activeModelLabel(in snapshot: BotConfigSnapshot) -> String? {
        for setting in snapshot.settings where setting.id == "model" {
            if case .select(let value, _, let optionLabels) = setting.value {
                return optionLabels[value] ?? value
            }
        }
        return nil
    }

    private func routineEnabled(_ routine: BotConfigRoutine, messageId: Int) -> Bool {
        if case .toggleRoutine(_, let id, let enabled) = configStore.pendingAction(
            accountId: accountId, messageId: messageId, target: "routine:\(routine.id)"),
            id == routine.id
        {
            return enabled
        }
        return routine.enabled
    }

    private func settingBool(_ setting: BotConfigSetting, fallback: Bool, messageId: Int) -> Bool {
        if case .setSettingBool(_, let id, let value) = configStore.pendingAction(
            accountId: accountId, messageId: messageId, target: "setting:\(setting.id)"),
            id == setting.id
        {
            return value
        }
        return fallback
    }

    private func settingString(_ setting: BotConfigSetting, fallback: String, messageId: Int) -> String {
        if case .setSettingString(_, let id, let value) = configStore.pendingAction(
            accountId: accountId, messageId: messageId, target: "setting:\(setting.id)"),
            id == setting.id
        {
            return value
        }
        return fallback
    }

    private func regularSettings(in snapshot: BotConfigSnapshot) -> [BotConfigSetting] {
        snapshot.settings.filter { !$0.id.hasPrefix("allow_") }
    }

    private func allPermissions(in snapshot: BotConfigSnapshot) -> [(
        id: String, label: String, grantedAt: String?, isLegacy: Bool
    )] {
        var result: [(id: String, label: String, grantedAt: String?, isLegacy: Bool)] = snapshot.permissions.map {
            ($0.id, $0.label, $0.grantedAt, false)
        }
        var seen = Set(result.map(\.id))
        for setting in snapshot.settings where setting.id.hasPrefix("allow_") {
            guard case .toggle(true) = setting.value, seen.insert(setting.id).inserted else { continue }
            let cleanLabel =
                setting.label.hasPrefix("Allow: ")
                ? String(setting.label.dropFirst("Allow: ".count))
                : setting.label
            result.append((setting.id, cleanLabel, nil, true))
        }
        return result
    }

    // MARK: - View Lifecycle

    override func loadView() {
        let root = BotConfigSheetRootView(frame: NSRect(x: 0, y: 0, width: 500, height: 640))
        root.onAppearanceChange = { [weak self] in self?.refreshUI() }

        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBarSeparator.boxType = .separator
        topBarSeparator.translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false

        leadingButton.bezelStyle = .rounded
        leadingButton.target = self
        leadingButton.action = #selector(leadingPressed)
        leadingButton.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = MacTypography.header
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        trailingButton.bezelStyle = .rounded
        trailingButton.target = self
        trailingButton.action = #selector(trailingPressed)
        trailingButton.translatesAutoresizingMaskIntoConstraints = false

        trailingSpinner.style = .spinning
        trailingSpinner.controlSize = .small
        trailingSpinner.isDisplayedWhenStopped = false
        trailingSpinner.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(leadingButton)
        topBar.addSubview(titleLabel)
        topBar.addSubview(trailingButton)
        topBar.addSubview(trailingSpinner)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentContainer

        contentStack.orientation = .vertical
        contentStack.alignment = .width
        contentStack.spacing = 16
        contentStack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 24, right: 20)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        documentContainer.addSubview(contentStack)

        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(scrollView)

        root.addSubview(topBar)
        root.addSubview(topBarSeparator)
        root.addSubview(contentHost)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 48),

            leadingButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 16),
            leadingButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            trailingButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -16),
            trailingButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            trailingSpinner.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -18),
            trailingSpinner.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            titleLabel.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingButton.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingButton.leadingAnchor, constant: -8),

            topBarSeparator.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topBarSeparator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBarSeparator.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            contentHost.topAnchor.constraint(equalTo: topBarSeparator.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            documentContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentContainer.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentContainer.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            contentStack.topAnchor.constraint(equalTo: documentContainer.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor),
        ])

        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loop = ObservationLoop { [weak self] in self?.handleStoreChange() }
        startDiscovery()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        requestTimeoutTask?.cancel()
        discoverTask?.cancel()
        copyClearTask?.cancel()
    }

    private func startDiscovery() {
        discoverTask?.cancel()
        if let initialMessageId {
            isDiscovering = false
            refreshUI()
            discoverTask = Task { [weak self] in
                guard let self else { return }
                await configStore.load(accountId: accountId, chatId: chatId, messageId: initialMessageId)
            }
            return
        }
        isDiscovering = true
        refreshUI()
        let messages = chatStore.messages
        discoverTask = Task { [weak self] in
            guard let self else { return }
            _ = await configStore.discoverLatest(in: messages, accountId: accountId, chatId: chatId)
            guard !Task.isCancelled else { return }
            isDiscovering = false
            refreshUI()
        }
    }

    private func handleStoreChange() {
        // Touch BotAvatarStore so avatar updates re-render header.
        _ = BotAvatarStore.shared.avatar(accountId: accountId, chatId: chatId)

        if let next = liveReduced?.snapshot, let activeMessageId {
            cachedSnapshot = next
            cachedMessageId = activeMessageId
            if next.state == .open {
                requestTimeoutTask?.cancel()
                requestState = .idle
            }
        }

        // Check seq advancement for document save completion.
        let currentSeq = displaySnapshot?.seq ?? 0
        if currentSeq != lastObservedSeq {
            lastObservedSeq = currentSeq
            reconcileDocumentSaveIfNeeded()
        }

        // Check document save error.
        if case .document(let docId) = route, let msgId = displayMessageId {
            let err = configStore.error(accountId: accountId, messageId: msgId, target: "doc:\(docId)")
            if err != lastObservedDocError {
                lastObservedDocError = err
                if let err, docSaveAttempt != nil {
                    docSaveAttempt = nil
                    docSaveError = err
                }
            }
        }

        // Check routine detail updates & errors.
        if case .routine(let routineId) = route, let msgId = displayMessageId {
            if let snapshot = displaySnapshot {
                if !snapshot.routines.contains(where: { $0.id == routineId }) {
                    // Routine was deleted: pop back to root.
                    route = .root
                    resetRoutineDetailState()
                } else if let liveDetail = snapshot.routineDetail, liveDetail.id == routineId {
                    cachedRoutineDetail = liveDetail
                    detailLoadState = .loaded
                }
            }
            let dErr = configStore.error(accountId: accountId, messageId: msgId, target: "routine-detail:\(routineId)")
            if dErr != lastObservedDetailError {
                lastObservedDetailError = dErr
                if dErr != nil, detailLoadState == .loading {
                    detailLoadState = .failed
                }
            }
            let rErr = configStore.error(accountId: accountId, messageId: msgId, target: "routine:\(routineId)")
            if rErr != lastObservedRoutineError {
                lastObservedRoutineError = rErr
                if let rErr, routineWaitingDelete {
                    routineWaitingDelete = false
                    routineDeleteError = rErr
                }
            }
        }

        refreshUI()
    }

    private func reconcileDocumentSaveIfNeeded() {
        guard case .document(let docId) = route,
            let attempt = docSaveAttempt,
            let snapshot = displaySnapshot,
            snapshot.seq > attempt.sentSeq,
            let doc = snapshot.documents.first(where: { $0.id == docId })
        else { return }

        docSaveAttempt = nil
        let normalizedReturned = doc.content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let notice = snapshot.notice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let looksLikeFailure = BotConfigFormatting.noticeIndicatesError(notice)
        let contentMatches = normalizedReturned == attempt.submittedContent
        let revAdvancedAsSaved =
            doc.rev != attempt.baseRev
            && (notice.lowercased().hasPrefix("saved ") || (!looksLikeFailure && notice.isEmpty))

        if contentMatches || revAdvancedAsSaved {
            exitDocEditing()
        } else {
            docSaveError = notice.isEmpty ? String(localized: "Could not save document.") : notice
        }
    }

    // MARK: - Top Bar & Navigation

    private func updateTopBar() {
        trailingSpinner.stopAnimation(nil)
        trailingButton.isHidden = true
        trailingButton.isEnabled = true
        trailingButton.keyEquivalent = ""
        leadingButton.isEnabled = true
        leadingButton.keyEquivalent = ""

        switch route {
        case .root:
            leadingButton.title = String(localized: "Close")
            leadingButton.keyEquivalent = "\u{1b}"
            titleLabel.stringValue = String(localized: "Bot settings")
            if displayMessageId != nil, displaySnapshot?.state == .open {
                trailingButton.title = ""
                trailingButton.image = NSImage(
                    systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "Refresh"))
                trailingButton.imagePosition = .imageOnly
                trailingButton.toolTip = String(localized: "Refresh")
                trailingButton.setAccessibilityLabel(String(localized: "Refresh"))
                trailingButton.isHidden = false
            }

        case .document(let docId):
            let doc = displaySnapshot?.documents.first(where: { $0.id == docId })
            titleLabel.stringValue = doc.map(BotConfigFormatting.documentTitle) ?? String(localized: "Document")
            trailingButton.image = nil
            trailingButton.imagePosition = .noImage
            if isEditingDoc {
                leadingButton.title = String(localized: "Cancel")
                leadingButton.isEnabled = docSaveAttempt == nil
                if docSaveAttempt != nil {
                    trailingSpinner.startAnimation(nil)
                } else {
                    trailingButton.title = String(localized: "Save")
                    trailingButton.isHidden = false
                    trailingButton.isEnabled = canSaveDocument
                }
            } else {
                leadingButton.title = String(localized: "Close")
                leadingButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
                leadingButton.imagePosition = .imageLeading
                leadingButton.title = String(localized: "Settings")
                if let doc, doc.editable, displaySnapshot?.state == .open {
                    trailingButton.title = String(localized: "Edit")
                    trailingButton.isHidden = false
                }
            }

        case .routine(let routineId):
            let routine = displaySnapshot?.routines.first(where: { $0.id == routineId })
            titleLabel.stringValue = routine?.label ?? String(localized: "Routines")
            leadingButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
            leadingButton.imagePosition = .imageLeading
            leadingButton.title = String(localized: "Routines")
            trailingButton.image = nil
            trailingButton.imagePosition = .noImage
            if let routine, routine.canEdit, displaySnapshot?.state == .open {
                trailingButton.title = String(localized: "Edit")
                trailingButton.isHidden = false
                let hasEditableTarget = currentRoutineDetail(for: routine) != nil || routine.spec != nil
                trailingButton.isEnabled = hasEditableTarget
            }
        }
        if case .root = route {
            leadingButton.image = nil
            leadingButton.imagePosition = .noImage
        } else if isEditingDoc {
            leadingButton.image = nil
            leadingButton.imagePosition = .noImage
        }
    }

    @objc private func leadingPressed() {
        switch route {
        case .root:
            dismiss(nil)
        case .document:
            if isEditingDoc {
                if docDraft != docInitialContent {
                    confirmDiscardDocumentChanges()
                } else {
                    exitDocEditing()
                    refreshUI()
                }
            } else {
                route = .root
                refreshUI()
            }
        case .routine:
            route = .root
            resetRoutineDetailState()
            refreshUI()
        }
    }

    @objc private func trailingPressed() {
        switch route {
        case .root:
            guard let msgId = displayMessageId else { return }
            let messages = chatStore.messages
            Task { [weak self] in
                guard let self else { return }
                await configStore.forceReload(accountId: accountId, chatId: chatId, messageId: msgId)
                if initialMessageId == nil {
                    _ = await configStore.discoverLatest(in: messages, accountId: accountId, chatId: chatId)
                }
            }

        case .document(let docId):
            guard let doc = displaySnapshot?.documents.first(where: { $0.id == docId }) else { return }
            if isEditingDoc {
                submitDocumentSave(doc: doc)
            } else {
                docDraft = doc.content
                docInitialContent = doc.content
                docBaseRev = doc.rev
                docSaveError = nil
                isEditingDoc = true
                refreshUI()
            }

        case .routine(let routineId):
            guard let msgId = displayMessageId,
                let routine = displaySnapshot?.routines.first(where: { $0.id == routineId })
            else { return }
            let editor = BotConfigRoutineEditorController(
                accountId: accountId,
                messageId: msgId,
                routine: routine,
                detail: currentRoutineDetail(for: routine)
            )
            presentAsSheet(editor)
        }
    }

    // MARK: - Main Render Dispatch

    private func refreshUI() {
        updateTopBar()

        // If editing a document, keep the active editor view mounted so typing doesn't lose cursor or selection.
        if case .document(let docId) = route, isEditingDoc,
            let snapshot = displaySnapshot,
            snapshot.documents.contains(where: { $0.id == docId })
        {
            scrollView.isHidden = true
            let editorView: BotConfigDocumentEditorView
            if let existing = activeEditorView, activeEditorDocId == docId {
                editorView = existing
            } else {
                activeEditorView?.removeFromSuperview()
                let created = BotConfigDocumentEditorView()
                created.translatesAutoresizingMaskIntoConstraints = false
                created.onTextChange = { [weak self] nextText in
                    self?.docDraft = nextText
                    self?.updateDocumentEditorMeta()
                }
                created.onKeepMyVersion = { [weak self] in
                    guard let self, let currentDoc = displaySnapshot?.documents.first(where: { $0.id == docId }) else { return }
                    docBaseRev = currentDoc.rev
                    submitDocumentSave(doc: currentDoc)
                }
                created.onUseBotVersion = { [weak self] in
                    self?.confirmUseBotDocumentVersion(docId: docId)
                }
                contentHost.addSubview(created)
                NSLayoutConstraint.activate([
                    created.topAnchor.constraint(equalTo: contentHost.topAnchor),
                    created.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                    created.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
                    created.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
                ])
                activeEditorView = created
                activeEditorDocId = docId
                created.setText(docDraft)
                editorView = created
            }
            editorView.isHidden = false
            updateDocumentEditorMeta()
            return
        }

        // Not editing a document: tear down editor view and show scrollView.
        activeEditorView?.removeFromSuperview()
        activeEditorView = nil
        activeEditorDocId = nil
        scrollView.isHidden = false

        for arranged in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        switch route {
        case .root:
            if let msgId = displayMessageId, let snapshot = displaySnapshot {
                if snapshot.state == .closed {
                    renderClosedState()
                } else {
                    renderRootProfile(snapshot: snapshot, messageId: msgId)
                }
            } else if isDiscovering {
                renderDiscoveringState()
            } else {
                renderRequestConfigState()
            }

        case .document(let docId):
            if let doc = displaySnapshot?.documents.first(where: { $0.id == docId }) {
                renderDocumentReader(doc: doc)
            } else {
                renderDiscoveringState()
            }

        case .routine(let routineId):
            if let msgId = displayMessageId,
                let snapshot = displaySnapshot,
                let routine = snapshot.routines.first(where: { $0.id == routineId })
            {
                renderRoutineDetail(snapshot: snapshot, routine: routine, messageId: msgId)
            } else {
                renderDiscoveringState()
            }
        }
    }

    // MARK: - Root Muse Profile

    private func renderRootProfile(snapshot: BotConfigSnapshot, messageId: Int) {
        contentStack.addArrangedSubview(makeProfileHeader(snapshot: snapshot))
        contentStack.addArrangedSubview(makeTabBar())

        if let notice = snapshot.notice, !notice.isEmpty {
            let noticeCard = makeCardContainer()
            let label = NSTextField(wrappingLabelWithString: notice)
            label.font = MacTypography.chatListDate
            label.textColor = .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            noticeCard.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: noticeCard.topAnchor, constant: 10),
                label.leadingAnchor.constraint(equalTo: noticeCard.leadingAnchor, constant: 14),
                label.trailingAnchor.constraint(equalTo: noticeCard.trailingAnchor, constant: -14),
                label.bottomAnchor.constraint(equalTo: noticeCard.bottomAnchor, constant: -10),
            ])
            contentStack.addArrangedSubview(noticeCard)
        }

        let sectionTitle = NSTextField(labelWithString: selectedTab.title)
        sectionTitle.font = NSFont.systemFont(ofSize: 18, weight: .bold)
        sectionTitle.textColor = .labelColor
        contentStack.addArrangedSubview(sectionTitle)

        switch selectedTab {
        case .identity:
            renderIdentitySection(snapshot: snapshot, messageId: messageId)
        case .routines:
            renderRoutinesSection(snapshot: snapshot, messageId: messageId)
        case .permissions:
            renderPermissionsSection(snapshot: snapshot, messageId: messageId)
        case .settings:
            renderSettingsSection(snapshot: snapshot, messageId: messageId)
        }
    }

    private func makeProfileHeader(snapshot: BotConfigSnapshot) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6

        let avatar = AvatarView()
        avatar.translatesAutoresizingMaskIntoConstraints = false
        if let chat = chatStore.chat {
            avatar.show(chat)
        } else if let item {
            avatar.show(item)
        } else {
            avatar.showProfile(id: chatId, name: botDisplayName, coreColor: nil, picture: nil)
        }
        if let poster = BotAvatarStore.shared.avatar(accountId: accountId, chatId: chatId)?.posterImage {
            avatar.showPicture(poster)
        }
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 80),
            avatar.heightAnchor.constraint(equalToConstant: 80),
        ])
        stack.addArrangedSubview(avatar)

        let nameLabel = NSTextField(wrappingLabelWithString: botDisplayName)
        nameLabel.font = NSFont.systemFont(ofSize: 20, weight: .bold)
        nameLabel.textColor = .labelColor
        nameLabel.alignment = .center
        stack.addArrangedSubview(nameLabel)

        if let model = activeModelLabel(in: snapshot) {
            let modelLabel = NSTextField(wrappingLabelWithString: model)
            modelLabel.font = MacTypography.chatListDate
            modelLabel.textColor = .secondaryLabelColor
            modelLabel.alignment = .center
            modelLabel.maximumNumberOfLines = 2
            modelLabel.lineBreakMode = .byWordWrapping
            stack.addArrangedSubview(modelLabel)
        }

        return stack
    }

    private func makeTabBar() -> NSView {
        let seg = NSSegmentedControl()
        seg.segmentCount = Tab.allCases.count
        seg.segmentStyle = .capsule
        seg.trackingMode = .selectOne
        for tab in Tab.allCases {
            if let img = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title) {
                seg.setImage(img, forSegment: tab.rawValue)
            }
            seg.setLabel(tab.title, forSegment: tab.rawValue)
            seg.setToolTip(tab.title, forSegment: tab.rawValue)
        }
        seg.selectedSegment = selectedTab.rawValue
        seg.target = self
        seg.action = #selector(tabChanged(_:))
        seg.translatesAutoresizingMaskIntoConstraints = false
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(seg)
        NSLayoutConstraint.activate([
            seg.topAnchor.constraint(equalTo: wrapper.topAnchor),
            seg.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            seg.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            seg.leadingAnchor.constraint(greaterThanOrEqualTo: wrapper.leadingAnchor),
            seg.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor),
        ])
        return wrapper
    }

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        guard let next = Tab(rawValue: sender.selectedSegment), next != selectedTab else { return }
        selectedTab = next
        refreshUI()
    }

    // MARK: - Tab 1: Identity

    private func renderIdentitySection(snapshot: BotConfigSnapshot, messageId: Int) {
        if snapshot.documents.isEmpty {
            contentStack.addArrangedSubview(
                makeEmptyStateCard(
                    symbol: "sparkles",
                    title: String(localized: "No documents shared"),
                    subtitle: String(localized: "This bot has not shared personality or memory files.")
                ))
            return
        }

        let soulDoc = snapshot.documents.first(where: { $0.id == "soul" })
        let memoryDoc = snapshot.documents.first(where: { $0.id == "memory" })
        let otherDocs = snapshot.documents.filter { $0.id != "soul" && $0.id != "memory" }

        if soulDoc != nil || memoryDoc != nil {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 12
            if let soulDoc {
                row.addArrangedSubview(
                    makeDocumentCard(
                        doc: soulDoc,
                        messageId: messageId,
                        title: "SOUL",
                        subtitle: String(localized: "Personality"),
                        symbol: "heart.fill",
                        colors: [
                            NSColor(red: 0.39, green: 0.21, blue: 0.67, alpha: 1),
                            NSColor(red: 0.57, green: 0.36, blue: 0.78, alpha: 1),
                        ],
                        minHeight: 124
                    ))
            }
            if let memoryDoc {
                row.addArrangedSubview(
                    makeDocumentCard(
                        doc: memoryDoc,
                        messageId: messageId,
                        title: "MEMORY",
                        subtitle: String(localized: "What it remembers"),
                        symbol: "bubble.left.fill",
                        colors: [
                            NSColor(red: 0.29, green: 0.44, blue: 0.16, alpha: 1),
                            NSColor(red: 0.48, green: 0.53, blue: 0.15, alpha: 1),
                        ],
                        minHeight: 124
                    ))
            }
            contentStack.addArrangedSubview(row)
        }

        for doc in otherDocs {
            let isRules = doc.id == "rules"
            contentStack.addArrangedSubview(
                makeDocumentCard(
                    doc: doc,
                    messageId: messageId,
                    title: isRules ? "RULES" : doc.name.replacingOccurrences(of: ".md", with: "").uppercased(),
                    subtitle: isRules ? String(localized: "Limits & behavior") : doc.name,
                    symbol: isRules ? "list.bullet.rectangle.fill" : "doc.text.fill",
                    colors: [
                        NSColor(red: 0.14, green: 0.34, blue: 0.70, alpha: 1),
                        NSColor(red: 0.23, green: 0.52, blue: 0.78, alpha: 1),
                    ],
                    minHeight: 92
                ))
        }
    }

    private func makeDocumentCard(
        doc: BotConfigDocument,
        messageId: Int,
        title: String,
        subtitle: String,
        symbol: String,
        colors: [NSColor],
        minHeight: CGFloat
    ) -> NSView {
        let pending = configStore.isPending(accountId: accountId, messageId: messageId, target: "doc:\(doc.id)")
        let preview = BotConfigFormatting.documentPreview(doc.content)
        let card = BotConfigGradientCard(
            title: title,
            subtitle: subtitle,
            preview: preview,
            symbol: symbol,
            readOnly: !doc.editable,
            pending: pending,
            colors: colors,
            minHeight: minHeight
        )
        card.onTap = { [weak self] in
            guard let self else { return }
            route = .document(doc.id)
            exitDocEditing()
            refreshUI()
        }
        return card
    }

    // MARK: - Tab 2: Routines

    private func renderRoutinesSection(snapshot: BotConfigSnapshot, messageId: Int) {
        if snapshot.routines.isEmpty {
            contentStack.addArrangedSubview(
                makeEmptyStateCard(
                    symbol: "clock",
                    title: String(localized: "No routines yet"),
                    subtitle: String(localized: "Ask the bot in chat to create a routine.")
                ))
            return
        }

        let card = makeCardContainer()
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .width
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: card.topAnchor),
            list.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        for (idx, routine) in snapshot.routines.enumerated() {
            if idx > 0 { list.addArrangedSubview(makeRowDivider()) }
            list.addArrangedSubview(makeRoutineRow(routine: routine, seq: snapshot.seq, messageId: messageId))
        }
        contentStack.addArrangedSubview(card)
    }

    private func makeRoutineRow(routine: BotConfigRoutine, seq: Int, messageId: Int) -> NSView {
        let target = "routine:\(routine.id)"
        let pending = configStore.isPending(accountId: accountId, messageId: messageId, target: target)
        let rowError = configStore.error(accountId: accountId, messageId: messageId, target: target)
        let enabled = routineEnabled(routine, messageId: messageId)

        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .width
        container.spacing = 4
        container.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let textButton = BotConfigClickableRowView()
        textButton.onClick = { [weak self] in
            self?.openRoutineDetail(routine: routine, snapshotSeq: seq)
        }

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(wrappingLabelWithString: routine.label)
        nameLabel.font = MacTypography.chatListTitle
        nameLabel.textColor = .labelColor
        nameLabel.maximumNumberOfLines = 2
        textStack.addArrangedSubview(nameLabel)

        if let summary = routine.summary, !summary.isEmpty {
            let summaryLabel = NSTextField(labelWithString: summary)
            summaryLabel.font = MacTypography.chatListDate
            summaryLabel.textColor = .secondaryLabelColor
            summaryLabel.lineBreakMode = .byTruncatingTail
            textStack.addArrangedSubview(summaryLabel)
        }

        if let statusLine = makeRoutineStatusLine(routine: routine, enabled: enabled) {
            textStack.addArrangedSubview(statusLine)
        }

        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.translatesAutoresizingMaskIntoConstraints = false

        textButton.addSubview(textStack)
        textButton.addSubview(chevron)
        NSLayoutConstraint.activate([
            textStack.topAnchor.constraint(equalTo: textButton.topAnchor),
            textStack.leadingAnchor.constraint(equalTo: textButton.leadingAnchor),
            textStack.bottomAnchor.constraint(equalTo: textButton.bottomAnchor),
            chevron.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 6),
            chevron.trailingAnchor.constraint(equalTo: textButton.trailingAnchor),
            chevron.centerYAnchor.constraint(equalTo: textButton.centerYAnchor),
        ])
        textButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(textButton)

        if pending {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            row.addArrangedSubview(spinner)
        }

        let toggle = BotConfigSwitch(isOn: enabled, isEnabled: !pending) { [weak self] nextValue in
            self?.toggleRoutine(routine, enabled: nextValue, seq: seq, messageId: messageId)
        }
        toggle.setAccessibilityLabel(routine.label)
        row.addArrangedSubview(toggle)

        container.addArrangedSubview(row)

        if let rowError {
            let errLabel = NSTextField(wrappingLabelWithString: rowError)
            errLabel.font = MacTypography.chatHeaderStatus
            errLabel.textColor = .systemRed
            container.addArrangedSubview(errLabel)
        }
        return container
    }

    private func makeRoutineStatusLine(routine: BotConfigRoutine, enabled: Bool) -> NSView? {
        let iconName: String?
        let text: String
        let color: NSColor
        if !enabled && (routine.failStreak ?? 0) >= 5 {
            iconName = "exclamationmark.triangle.fill"
            text = String(localized: "Paused after repeated errors")
            color = .systemRed
        } else if !enabled {
            iconName = "pause.circle"
            text = String(localized: "Paused")
            color = .secondaryLabelColor
        } else if let schedule = BotConfigFormatting.scheduleLabel(for: routine) {
            iconName = nil
            text = schedule
            color = .secondaryLabelColor
        } else {
            return nil
        }
        let line = NSStackView()
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 4
        if let iconName, let img = NSImage(systemSymbolName: iconName, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            iv.contentTintColor = color
            line.addArrangedSubview(iv)
        }
        let label = NSTextField(labelWithString: text)
        label.font = MacTypography.chatListDate
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        line.addArrangedSubview(label)
        return line
    }

    private func toggleRoutine(_ routine: BotConfigRoutine, enabled: Bool, seq: Int, messageId: Int) {
        Task { [weak self] in
            guard let self else { return }
            await configStore.sendAction(
                .toggleRoutine(seq: seq, id: routine.id, enabled: enabled),
                summary: enabled
                    ? String(localized: "Enabled \(routine.label)")
                    : String(localized: "Paused \(routine.label)"),
                accountId: accountId,
                messageId: messageId
            )
        }
    }

    // MARK: - Tab 3: Permissions

    private func renderPermissionsSection(snapshot: BotConfigSnapshot, messageId: Int) {
        let perms = allPermissions(in: snapshot)
        if perms.isEmpty {
            contentStack.addArrangedSubview(
                makeEmptyStateCard(
                    symbol: "checkmark.shield",
                    title: String(localized: "No permanent permissions"),
                    subtitle: String(localized: "Permissions appear here when you tap Always allow on an approval card.")
                ))
            return
        }

        let card = makeCardContainer()
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .width
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: card.topAnchor),
            list.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        for (idx, perm) in perms.enumerated() {
            if idx > 0 { list.addArrangedSubview(makeRowDivider()) }
            let target = perm.isLegacy ? "setting:\(perm.id)" : "perm:\(perm.id)"
            let pending = configStore.isPending(accountId: accountId, messageId: messageId, target: target)
            let rowError = configStore.error(accountId: accountId, messageId: messageId, target: target)

            let container = NSStackView()
            container.orientation = .vertical
            container.alignment = .width
            container.spacing = 4
            container.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10

            let labels = NSStackView()
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 2
            let title = NSTextField(wrappingLabelWithString: perm.label)
            title.font = MacTypography.chatListTitle
            title.textColor = .labelColor
            labels.addArrangedSubview(title)
            if let grantedAt = perm.grantedAt, let date = BotConfigFormatting.parseISO(grantedAt) {
                let dateLabel = NSTextField(labelWithString: BotConfigFormatting.shortDate(date))
                dateLabel.font = MacTypography.chatHeaderStatus
                dateLabel.textColor = .secondaryLabelColor
                labels.addArrangedSubview(dateLabel)
            }
            labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(labels)

            if pending {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                row.addArrangedSubview(spinner)
            } else {
                let revoke = BotConfigActionButton(title: String(localized: "Revoke"), destructive: true) { [weak self] in
                    self?.confirmRevoke(
                        PendingRevokePermission(
                            id: perm.id, label: perm.label, isLegacySetting: perm.isLegacy, messageId: messageId))
                }
                row.addArrangedSubview(revoke)
            }

            container.addArrangedSubview(row)

            if let rowError {
                let errLabel = NSTextField(wrappingLabelWithString: rowError)
                errLabel.font = MacTypography.chatHeaderStatus
                errLabel.textColor = .systemRed
                container.addArrangedSubview(errLabel)
            }
            list.addArrangedSubview(container)
        }
        contentStack.addArrangedSubview(card)

        let footer = NSTextField(
            wrappingLabelWithString: String(localized: "Actions this bot can run without asking for approval each time."))
        footer.font = MacTypography.chatListDate
        footer.textColor = .secondaryLabelColor
        contentStack.addArrangedSubview(footer)
    }

    private func confirmRevoke(_ item: PendingRevokePermission) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Revoke \(item.label)?")
        alert.informativeText = String(localized: "Next time, the bot will ask for approval again.")
        alert.addButton(withTitle: String(localized: "Revoke")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            guard let snap = configStore.state(accountId: accountId, messageId: item.messageId)?.snapshot,
                snap.state == .open
            else { return }
            Task { [weak self] in
                guard let self else { return }
                if item.isLegacySetting {
                    await configStore.sendAction(
                        .setSettingBool(seq: snap.seq, id: item.id, value: false),
                        summary: String(localized: "Revoked \(item.label)"),
                        accountId: accountId,
                        messageId: item.messageId
                    )
                } else {
                    await configStore.sendAction(
                        .revokePermission(seq: snap.seq, id: item.id),
                        summary: String(localized: "Revoked \(item.label)"),
                        accountId: accountId,
                        messageId: item.messageId
                    )
                }
            }
        }
    }

    // MARK: - Tab 4: Settings & Commands

    private func renderSettingsSection(snapshot: BotConfigSnapshot, messageId: Int) {
        let items = regularSettings(in: snapshot)
        if items.isEmpty && snapshot.commands.isEmpty {
            contentStack.addArrangedSubview(
                makeEmptyStateCard(
                    symbol: "gearshape",
                    title: String(localized: "No settings available"),
                    subtitle: String(localized: "This bot has no configurable settings.")
                ))
            return
        }

        if !items.isEmpty {
            let card = makeCardContainer()
            let list = NSStackView()
            list.orientation = .vertical
            list.alignment = .width
            list.spacing = 0
            list.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(list)
            NSLayoutConstraint.activate([
                list.topAnchor.constraint(equalTo: card.topAnchor),
                list.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                list.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                list.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            ])
            for (idx, setting) in items.enumerated() {
                if idx > 0 { list.addArrangedSubview(makeRowDivider()) }
                list.addArrangedSubview(makeSettingRow(setting: setting, seq: snapshot.seq, messageId: messageId))
            }
            contentStack.addArrangedSubview(card)
        }

        if !snapshot.commands.isEmpty {
            let header = NSTextField(labelWithString: String(localized: "Commands"))
            header.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            header.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(header)

            let card = makeCardContainer()
            let list = NSStackView()
            list.orientation = .vertical
            list.alignment = .width
            list.spacing = 0
            list.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(list)
            NSLayoutConstraint.activate([
                list.topAnchor.constraint(equalTo: card.topAnchor),
                list.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                list.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                list.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            ])
            for (idx, cmd) in snapshot.commands.enumerated() {
                if idx > 0 { list.addArrangedSubview(makeRowDivider()) }
                list.addArrangedSubview(makeCommandRow(cmd: cmd))
            }
            contentStack.addArrangedSubview(card)
        }
    }

    private func makeSettingRow(setting: BotConfigSetting, seq: Int, messageId: Int) -> NSView {
        let target = "setting:\(setting.id)"
        let pending = configStore.isPending(accountId: accountId, messageId: messageId, target: target)
        let rowError = configStore.error(accountId: accountId, messageId: messageId, target: target)

        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .width
        container.spacing = 6
        container.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let label = NSTextField(wrappingLabelWithString: setting.label)
        label.font = MacTypography.chatListTitle
        label.textColor = .labelColor
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)

        if pending {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            row.addArrangedSubview(spinner)
        }

        switch setting.value {
        case .toggle(let current):
            let currentVal = settingBool(setting, fallback: current, messageId: messageId)
            let toggle = BotConfigSwitch(isOn: currentVal, isEnabled: !pending) { [weak self] nextValue in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    await configStore.sendAction(
                        .setSettingBool(seq: seq, id: setting.id, value: nextValue),
                        summary: String(localized: "Updated \(setting.label)"),
                        accountId: accountId,
                        messageId: messageId
                    )
                }
            }
            toggle.setAccessibilityLabel(setting.label)
            row.addArrangedSubview(toggle)

        case .select(let current, let options, let optionLabels):
            let currentVal = settingString(setting, fallback: current, messageId: messageId)
            let popup = BotConfigPopUpButton(
                options: options,
                labels: options.map { optionLabels[$0] ?? $0 },
                selected: currentVal,
                isEnabled: !pending
            ) { [weak self] nextValue in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    await configStore.sendAction(
                        .setSettingString(seq: seq, id: setting.id, value: nextValue),
                        summary: String(localized: "Updated \(setting.label)"),
                        accountId: accountId,
                        messageId: messageId
                    )
                }
            }
            popup.setAccessibilityLabel(setting.label)
            row.addArrangedSubview(popup)
        }

        container.addArrangedSubview(row)

        if let rowError {
            let errRow = NSStackView()
            errRow.orientation = .horizontal
            errRow.alignment = .centerY
            errRow.spacing = 8
            let errLabel = NSTextField(wrappingLabelWithString: rowError)
            errLabel.font = MacTypography.chatHeaderStatus
            errLabel.textColor = .systemRed
            errLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let dismissBtn = BotConfigActionButton(title: String(localized: "Dismiss"), destructive: false) { [weak self] in
                guard let self else { return }
                configStore.clearError(accountId: accountId, messageId: messageId, target: target)
            }
            errRow.addArrangedSubview(errLabel)
            errRow.addArrangedSubview(dismissBtn)
            container.addArrangedSubview(errRow)
        }

        return container
    }

    private func makeCommandRow(cmd: BotConfigCommand) -> NSView {
        let isCopied = copiedCommandId == cmd.id
        let clickable = BotConfigClickableRowView()
        clickable.onClick = { [weak self] in
            guard let self else { return }
            let textToCopy = cmd.args != nil ? "/\(cmd.name) " : "/\(cmd.name)"
            SystemActions.copy(textToCopy)
            copiedCommandId = cmd.id
            copyClearTask?.cancel()
            copyClearTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(1.5))
                } catch {
                    return
                }
                guard let self, copiedCommandId == cmd.id else { return }
                copiedCommandId = nil
                refreshUI()
            }
            refreshUI()
        }
        clickable.setAccessibilityHelp(String(localized: "Copies command"))

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false

        let labels = NSStackView()
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2

        let topLine = NSStackView()
        topLine.orientation = .horizontal
        topLine.alignment = .firstBaseline
        topLine.spacing = 6
        let cmdLabel = NSTextField(labelWithString: "/\(cmd.name)")
        cmdLabel.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        cmdLabel.textColor = .labelColor
        topLine.addArrangedSubview(cmdLabel)
        if let args = cmd.args {
            let argsLabel = NSTextField(labelWithString: args)
            argsLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            argsLabel.textColor = .secondaryLabelColor
            argsLabel.lineBreakMode = .byTruncatingTail
            topLine.addArrangedSubview(argsLabel)
        }
        labels.addArrangedSubview(topLine)

        if !cmd.description.isEmpty {
            let descLabel = NSTextField(wrappingLabelWithString: cmd.description)
            descLabel.font = MacTypography.chatListDate
            descLabel.textColor = .secondaryLabelColor
            descLabel.maximumNumberOfLines = 2
            labels.addArrangedSubview(descLabel)
        }
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(labels)

        if isCopied {
            let badge = NSStackView()
            badge.orientation = .horizontal
            badge.alignment = .centerY
            badge.spacing = 4
            if let img = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) {
                let iv = NSImageView(image: img)
                iv.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
                iv.contentTintColor = .controlAccentColor
                badge.addArrangedSubview(iv)
            }
            let copiedLabel = NSTextField(labelWithString: String(localized: "Copied"))
            copiedLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            copiedLabel.textColor = .controlAccentColor
            badge.addArrangedSubview(copiedLabel)
            row.addArrangedSubview(badge)
        } else if let img = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            iv.contentTintColor = .secondaryLabelColor
            row.addArrangedSubview(iv)
        }

        clickable.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: clickable.topAnchor),
            row.leadingAnchor.constraint(equalTo: clickable.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: clickable.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: clickable.bottomAnchor),
        ])
        return clickable
    }

    // MARK: - Empty / Closed / Discovering States

    private func renderDiscoveringState() {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .centerX
        box.edgeInsets = NSEdgeInsets(top: 120, left: 20, bottom: 40, right: 20)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.startAnimation(nil)
        box.addArrangedSubview(spinner)
        contentStack.addArrangedSubview(box)
    }

    private func renderClosedState() {
        let box = makeCenteredActionState(
            symbol: "clock.arrow.circlepath",
            spinning: false,
            title: String(localized: "These settings are out of date"),
            subtitle: String(localized: "Request the latest settings from this bot."),
            buttonTitle: String(localized: "Get latest settings"),
            buttonEnabled: requestState != .requesting
        ) { [weak self] in
            self?.requestFreshSettings()
        }
        contentStack.addArrangedSubview(box)
    }

    private func renderRequestConfigState() {
        let symbol: String
        let title: String
        let subtitle: String
        let buttonTitle: String?
        switch requestState {
        case .requesting:
            symbol = "gearshape"
            title = String(localized: "Asking the bot for its settings…")
            subtitle = ""
            buttonTitle = nil
        case .timedOut:
            symbol = "exclamationmark.triangle"
            title = String(localized: "The bot didn't respond")
            subtitle = String(localized: "Check that the bot is online and try again.")
            buttonTitle = String(localized: "Try again")
        case .failed:
            symbol = "exclamationmark.triangle"
            title = String(localized: "The bot didn't respond")
            subtitle = String(localized: "Couldn't send the request to this chat.")
            buttonTitle = String(localized: "Try again")
        case .idle:
            symbol = "gearshape"
            title = String(localized: "No settings loaded yet")
            subtitle = String(localized: "Request the bot's current settings to view or edit them here.")
            buttonTitle = String(localized: "Get settings")
        }

        let box = makeCenteredActionState(
            symbol: symbol,
            spinning: requestState == .requesting,
            title: title,
            subtitle: subtitle,
            buttonTitle: buttonTitle,
            buttonEnabled: requestState != .requesting
        ) { [weak self] in
            self?.requestFreshSettings()
        }
        contentStack.addArrangedSubview(box)
    }

    private func requestFreshSettings() {
        guard requestState != .requesting else { return }
        requestTimeoutTask?.cancel()
        requestState = .requesting
        refreshUI()
        requestTimeoutTask = Task { [weak self] in
            guard let self else { return }
            let sent = await chatStore.sendAuxiliaryCommand("/config")
            guard !Task.isCancelled else { return }
            if !sent {
                requestState = .failed
                refreshUI()
                return
            }
            do {
                try await Task.sleep(for: .seconds(20))
            } catch {
                return
            }
            if requestState == .requesting {
                if let discovered = await configStore.discoverLatest(
                    in: chatStore.messages, accountId: accountId, chatId: chatId)
                {
                    overrideMessageId = discovered
                }
                if displaySnapshot?.state != .open {
                    requestState = .timedOut
                } else {
                    requestState = .idle
                }
                refreshUI()
            }
        }
    }

    // MARK: - Document Reader & Editor

    private func renderDocumentReader(doc: BotConfigDocument) {
        let desc = NSTextField(wrappingLabelWithString: BotConfigFormatting.documentDescription(for: doc))
        desc.font = MacTypography.chatListDate
        desc.textColor = .secondaryLabelColor
        contentStack.addArrangedSubview(desc)

        let card = makeCardContainer()
        let textLabel = NSTextField(wrappingLabelWithString: "")
        textLabel.isSelectable = true
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        if doc.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textLabel.stringValue = String(localized: "Empty document.")
            textLabel.font = MacTypography.body
            textLabel.textColor = .secondaryLabelColor
        } else {
            let rendered = NSMutableAttributedString(BotConfigFormatting.renderedMarkdown(doc.content))
            let fullRange = NSRange(location: 0, length: rendered.length)
            rendered.addAttribute(.foregroundColor, value: NSColor.labelColor, range: fullRange)
            rendered.enumerateAttribute(.font, in: fullRange) { value, range, _ in
                if value == nil {
                    rendered.addAttribute(.font, value: MacTypography.body, range: range)
                }
            }
            textLabel.attributedStringValue = rendered
        }
        card.addSubview(textLabel)
        NSLayoutConstraint.activate([
            textLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            textLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            textLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            textLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        contentStack.addArrangedSubview(card)
    }

    private var normalizedDocDraft: String {
        docDraft.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private var docScalarCount: Int { normalizedDocDraft.unicodeScalars.count }

    private var docEncodedByteCount: Int {
        guard case .document(let docId) = route, let snapshot = displaySnapshot else {
            return normalizedDocDraft.utf8.count
        }
        let title = snapshot.documents.first(where: { $0.id == docId })?.name ?? docId
        return BotConfigReducer.encodedActionByteCount(
            .updateDocument(seq: snapshot.seq, id: docId, baseRev: docBaseRev, content: normalizedDocDraft),
            summary: String(localized: "Updated \(title)"),
            snapshot: snapshot
        ) ?? normalizedDocDraft.utf8.count
    }

    private var isDocOverLimit: Bool {
        docScalarCount > BotConfigReducer.maxDocContentCodePoints || docEncodedByteCount > BotConfigReducer.maxUpdateBytes
    }

    private var showDocLimitCounter: Bool {
        docScalarCount >= Int(Double(BotConfigReducer.maxDocContentCodePoints) * 0.8)
            || docEncodedByteCount >= Int(Double(BotConfigReducer.maxUpdateBytes) * 0.8)
    }

    private var canSaveDocument: Bool {
        guard isEditingDoc, docSaveAttempt == nil, let snapshot = displaySnapshot, snapshot.state == .open, !isDocOverLimit
        else { return false }
        return docDraft != docInitialContent
    }

    private func updateDocumentEditorMeta() {
        updateTopBar()
        guard let editorView = activeEditorView else { return }
        let counterText: String?
        if showDocLimitCounter {
            if docEncodedByteCount > BotConfigReducer.maxUpdateBytes {
                counterText = String(localized: "Text is too large to send.")
            } else {
                counterText = String(
                    localized: "\(docScalarCount) of \(BotConfigReducer.maxDocContentCodePoints) characters")
            }
        } else {
            counterText = nil
        }
        editorView.update(
            error: docSaveError,
            isSaving: docSaveAttempt != nil,
            canKeepVersion: docSaveAttempt == nil && !isDocOverLimit,
            counterText: counterText,
            isOverLimit: isDocOverLimit
        )
    }

    private func submitDocumentSave(doc: BotConfigDocument) {
        guard let msgId = displayMessageId, let snapshot = displaySnapshot else { return }
        let targetKey = "doc:\(doc.id)"
        docSaveError = nil
        configStore.clearError(accountId: accountId, messageId: msgId, target: targetKey)
        let contentToSend = normalizedDocDraft
        let revToSend = docBaseRev
        let seq = snapshot.seq
        docSaveAttempt = DocumentSaveAttempt(sentSeq: seq, baseRev: revToSend, submittedContent: contentToSend)
        updateDocumentEditorMeta()

        Task { [weak self] in
            guard let self else { return }
            let ok = await configStore.sendAction(
                .updateDocument(seq: seq, id: doc.id, baseRev: revToSend, content: contentToSend),
                summary: String(localized: "Updated \(doc.name)"),
                accountId: accountId,
                messageId: msgId
            )
            if !ok {
                docSaveAttempt = nil
                docSaveError =
                    configStore.error(accountId: accountId, messageId: msgId, target: targetKey)
                    ?? String(localized: "Could not save document.")
                updateDocumentEditorMeta()
            }
        }
    }

    private func confirmDiscardDocumentChanges() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Discard changes?")
        alert.addButton(withTitle: String(localized: "Discard changes")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            exitDocEditing()
            refreshUI()
        }
    }

    private func confirmUseBotDocumentVersion(docId: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Replace your edits with the bot's version?")
        alert.addButton(withTitle: String(localized: "Use bot's version")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                let doc = displaySnapshot?.documents.first(where: { $0.id == docId })
            else { return }
            docDraft = doc.content
            docInitialContent = doc.content
            docBaseRev = doc.rev
            docSaveError = nil
            activeEditorView?.setText(docDraft)
            updateDocumentEditorMeta()
        }
    }

    private func exitDocEditing() {
        docSaveAttempt = nil
        docSaveError = nil
        isEditingDoc = false
    }

    // MARK: - Routine Detail

    private func resetRoutineDetailState() {
        detailLoadState = .idle
        cachedRoutineDetail = nil
        routineWaitingDelete = false
        routineDeleteError = nil
        routineRunFeedback = nil
        lastObservedDetailError = nil
        lastObservedRoutineError = nil
    }

    private func openRoutineDetail(routine: BotConfigRoutine, snapshotSeq: Int) {
        resetRoutineDetailState()
        route = .routine(routine.id)
        if let liveDetail = displaySnapshot?.routineDetail, liveDetail.id == routine.id {
            cachedRoutineDetail = liveDetail
            detailLoadState = .loaded
        } else if supportsRoutineDetail(routine) {
            requestRoutineDetail(routineId: routine.id, seq: snapshotSeq)
        }
        refreshUI()
    }

    private func supportsRoutineDetail(_ routine: BotConfigRoutine) -> Bool {
        routine.canEdit || routine.rev != nil
    }

    private func currentRoutineDetail(for routine: BotConfigRoutine) -> BotConfigRoutineDetail? {
        if let live = displaySnapshot?.routineDetail, live.id == routine.id { return live }
        if let cachedRoutineDetail, let rev = routine.rev, cachedRoutineDetail.rev == rev {
            return cachedRoutineDetail
        }
        return nil
    }

    private func requestRoutineDetail(routineId: String, seq: Int) {
        guard detailLoadState != .loading, let msgId = displayMessageId else { return }
        detailLoadState = .loading
        configStore.clearError(accountId: accountId, messageId: msgId, target: "routine-detail:\(routineId)")
        Task { [weak self] in
            guard let self else { return }
            let ok = await configStore.sendAction(
                .openRoutine(seq: seq, id: routineId),
                summary: nil,
                accountId: accountId,
                messageId: msgId
            )
            if !ok, detailLoadState == .loading {
                detailLoadState = .failed
                refreshUI()
            }
        }
    }

    private func renderRoutineDetail(snapshot: BotConfigSnapshot, routine: BotConfigRoutine, messageId: Int) {
        let routineTarget = "routine:\(routine.id)"
        let runTarget = "routine-run:\(routine.id)"
        let isTogglePending = configStore.isPending(accountId: accountId, messageId: messageId, target: routineTarget)
        let isRunPending = configStore.isPending(accountId: accountId, messageId: messageId, target: runTarget)
        let routineError = configStore.error(accountId: accountId, messageId: messageId, target: routineTarget)
        let runError = configStore.error(accountId: accountId, messageId: messageId, target: runTarget)
        let enabled = routineEnabled(routine, messageId: messageId)
        let detail = currentRoutineDetail(for: routine)

        // Enabled toggle section
        let enabledCard = makeCardContainer()
        let enabledStack = NSStackView()
        enabledStack.orientation = .vertical
        enabledStack.alignment = .width
        enabledStack.spacing = 6
        enabledStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        enabledStack.translatesAutoresizingMaskIntoConstraints = false
        let enabledRow = NSStackView()
        enabledRow.orientation = .horizontal
        enabledRow.alignment = .centerY
        let enabledLabel = NSTextField(labelWithString: String(localized: "Enabled"))
        enabledLabel.font = MacTypography.chatListTitle
        enabledLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        enabledRow.addArrangedSubview(enabledLabel)
        if isTogglePending && !routineWaitingDelete {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            enabledRow.addArrangedSubview(spinner)
        }
        let toggle = BotConfigSwitch(isOn: enabled, isEnabled: !isTogglePending && snapshot.state == .open) { [weak self] next in
            self?.toggleRoutine(routine, enabled: next, seq: snapshot.seq, messageId: messageId)
        }
        enabledRow.addArrangedSubview(toggle)
        enabledStack.addArrangedSubview(enabledRow)
        if let routineError, !routineWaitingDelete {
            let err = NSTextField(wrappingLabelWithString: routineError)
            err.font = MacTypography.chatHeaderStatus
            err.textColor = .systemRed
            enabledStack.addArrangedSubview(err)
        }
        enabledCard.addSubview(enabledStack)
        pinEdges(enabledStack, to: enabledCard)
        contentStack.addArrangedSubview(enabledCard)

        // Instruction section
        contentStack.addArrangedSubview(makeSectionHeader(String(localized: "Instruction")))
        let instrCard = makeCardContainer()
        let instrStack = NSStackView()
        instrStack.orientation = .vertical
        instrStack.alignment = .leading
        instrStack.spacing = 8
        instrStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        instrStack.translatesAutoresizingMaskIntoConstraints = false
        if let detail {
            let promptLabel = NSTextField(wrappingLabelWithString: detail.prompt)
            promptLabel.font = MacTypography.body
            promptLabel.textColor = .labelColor
            promptLabel.isSelectable = true
            instrStack.addArrangedSubview(promptLabel)
        } else {
            if let summary = routine.summary {
                let summaryLabel = NSTextField(wrappingLabelWithString: summary)
                summaryLabel.font = MacTypography.body
                summaryLabel.textColor = .labelColor
                instrStack.addArrangedSubview(summaryLabel)
            }
            if detailLoadState == .loading {
                let loadRow = NSStackView()
                loadRow.orientation = .horizontal
                loadRow.alignment = .centerY
                loadRow.spacing = 8
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                let lbl = NSTextField(labelWithString: String(localized: "Loading full instruction…"))
                lbl.font = MacTypography.chatListDate
                lbl.textColor = .secondaryLabelColor
                loadRow.addArrangedSubview(spinner)
                loadRow.addArrangedSubview(lbl)
                instrStack.addArrangedSubview(loadRow)
            } else if supportsRoutineDetail(routine) {
                let loadBtn = BotConfigActionButton(
                    title: String(localized: "Load full instruction"), destructive: false
                ) { [weak self] in
                    self?.requestRoutineDetail(routineId: routine.id, seq: snapshot.seq)
                    self?.refreshUI()
                }
                loadBtn.isEnabled = snapshot.state == .open
                instrStack.addArrangedSubview(loadBtn)
            } else if routine.summary == nil {
                let noneLabel = NSTextField(
                    wrappingLabelWithString: String(localized: "Instruction details are not shared by this bot."))
                noneLabel.font = MacTypography.chatListDate
                noneLabel.textColor = .secondaryLabelColor
                instrStack.addArrangedSubview(noneLabel)
            }
        }
        instrCard.addSubview(instrStack)
        pinEdges(instrStack, to: instrCard)
        contentStack.addArrangedSubview(instrCard)

        // Schedule section
        var scheduleRows: [(String, String)] = []
        if let scheduleText = BotConfigFormatting.scheduleLabel(for: routine) {
            scheduleRows.append((String(localized: "Repeats"), scheduleText))
        }
        if case .daily(_, _, _, let tz) = routine.spec {
            scheduleRows.append((String(localized: "Time zone"), BotConfigFormatting.localizedTimeZoneName(tz)))
        }
        if enabled, let nextRunAt = routine.nextRunAt, let date = BotConfigFormatting.parseISO(nextRunAt) {
            scheduleRows.append((String(localized: "Next run"), BotConfigFormatting.relativeOrDate(date)))
        }
        if !scheduleRows.isEmpty {
            contentStack.addArrangedSubview(makeSectionHeader(String(localized: "Schedule")))
            contentStack.addArrangedSubview(makeKeyValueCard(rows: scheduleRows))
        }

        // Last run section
        if routine.lastRunAt != nil || (routine.runs ?? 0) > 0 || routine.lastError != nil {
            contentStack.addArrangedSubview(makeSectionHeader(String(localized: "Last run")))
            let lastCard = makeCardContainer()
            let lastList = NSStackView()
            lastList.orientation = .vertical
            lastList.alignment = .width
            lastList.spacing = 0
            lastList.translatesAutoresizingMaskIntoConstraints = false
            var hasRows = false
            if let lastRunAt = routine.lastRunAt, let date = BotConfigFormatting.parseISO(lastRunAt) {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .centerY
                row.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
                let dateLabel = NSTextField(labelWithString: BotConfigFormatting.relativeOrDate(date))
                dateLabel.font = MacTypography.body
                dateLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(dateLabel)
                if let badge = makeRoutineRunStatusBadge(routine.lastStatus) {
                    row.addArrangedSubview(badge)
                }
                lastList.addArrangedSubview(row)
                hasRows = true
            }
            if let runs = routine.runs, runs > 0 {
                if hasRows { lastList.addArrangedSubview(makeRowDivider()) }
                lastList.addArrangedSubview(makeKeyValueRow(label: String(localized: "Total runs"), value: "\(runs)"))
                hasRows = true
            }
            if let lastError = routine.lastError {
                if hasRows { lastList.addArrangedSubview(makeRowDivider()) }
                let errWrap = NSStackView()
                errWrap.orientation = .vertical
                errWrap.alignment = .width
                errWrap.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
                let errLabel = NSTextField(wrappingLabelWithString: lastError)
                errLabel.font = MacTypography.chatListDate
                errLabel.textColor = .systemRed
                errWrap.addArrangedSubview(errLabel)
                lastList.addArrangedSubview(errWrap)
            }
            lastCard.addSubview(lastList)
            pinEdges(lastList, to: lastCard)
            contentStack.addArrangedSubview(lastCard)
        }

        // Run now action
        if routine.canRunNow {
            let runCard = makeCardContainer()
            let runStack = NSStackView()
            runStack.orientation = .vertical
            runStack.alignment = .width
            runStack.spacing = 6
            runStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
            runStack.translatesAutoresizingMaskIntoConstraints = false

            let runRow = NSStackView()
            runRow.orientation = .horizontal
            runRow.alignment = .centerY
            runRow.spacing = 8
            let runBtn = BotConfigActionButton(title: String(localized: "Run now"), destructive: false) { [weak self] in
                guard let self else { return }
                routineRunFeedback = nil
                Task { [weak self] in
                    guard let self else { return }
                    let ok = await configStore.sendAction(
                        .runRoutine(seq: snapshot.seq, id: routine.id),
                        summary: String(localized: "Ran \(routine.label)"),
                        accountId: accountId,
                        messageId: messageId
                    )
                    if ok {
                        routineRunFeedback = String(localized: "Run requested")
                        refreshUI()
                    }
                }
            }
            runBtn.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
            runBtn.imagePosition = .imageLeading
            runBtn.isEnabled = !isRunPending && snapshot.state == .open
            runRow.addArrangedSubview(runBtn)

            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            runRow.addArrangedSubview(spacer)

            if isRunPending {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                runRow.addArrangedSubview(spinner)
            } else if let routineRunFeedback {
                let fb = NSTextField(labelWithString: routineRunFeedback)
                fb.font = MacTypography.chatHeaderStatus
                fb.textColor = .secondaryLabelColor
                runRow.addArrangedSubview(fb)
            }
            runStack.addArrangedSubview(runRow)
            if let runError {
                let err = NSTextField(wrappingLabelWithString: runError)
                err.font = MacTypography.chatHeaderStatus
                err.textColor = .systemRed
                runStack.addArrangedSubview(err)
            }
            runCard.addSubview(runStack)
            pinEdges(runStack, to: runCard)
            contentStack.addArrangedSubview(runCard)
        }

        // Delete routine action
        if routine.canDelete {
            let delCard = makeCardContainer()
            let delStack = NSStackView()
            delStack.orientation = .vertical
            delStack.alignment = .centerX
            delStack.spacing = 6
            delStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
            delStack.translatesAutoresizingMaskIntoConstraints = false

            if routineWaitingDelete {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                delStack.addArrangedSubview(spinner)
            } else {
                let delBtn = BotConfigActionButton(title: String(localized: "Delete routine"), destructive: true) { [weak self] in
                    self?.confirmDeleteRoutine(routine: routine, messageId: messageId)
                }
                delBtn.isEnabled = snapshot.state == .open
                delStack.addArrangedSubview(delBtn)
            }

            if let routineDeleteError {
                let err = NSTextField(wrappingLabelWithString: routineDeleteError)
                err.font = MacTypography.chatHeaderStatus
                err.textColor = .systemRed
                delStack.addArrangedSubview(err)
            }
            delCard.addSubview(delStack)
            pinEdges(delStack, to: delCard)
            contentStack.addArrangedSubview(delCard)
        }
    }

    private func confirmDeleteRoutine(routine: BotConfigRoutine, messageId: Int) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete \(routine.label)?")
        alert.informativeText = String(localized: "This removes the routine from the bot.")
        alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            guard let snap = configStore.state(accountId: accountId, messageId: messageId)?.snapshot,
                snap.state == .open
            else { return }
            routineWaitingDelete = true
            routineDeleteError = nil
            refreshUI()
            Task { [weak self] in
                guard let self else { return }
                let ok = await configStore.sendAction(
                    .deleteRoutine(seq: snap.seq, id: routine.id),
                    summary: String(localized: "Deleted \(routine.label)"),
                    accountId: accountId,
                    messageId: messageId
                )
                if !ok {
                    routineWaitingDelete = false
                    routineDeleteError =
                        configStore.error(accountId: accountId, messageId: messageId, target: "routine:\(routine.id)")
                        ?? String(localized: "Could not delete routine.")
                    refreshUI()
                }
            }
        }
    }

    private func makeRoutineRunStatusBadge(_ status: String?) -> NSView? {
        let label: String
        let symbol: String
        let color: NSColor
        switch status {
        case "ok":
            label = String(localized: "OK")
            symbol = "checkmark.circle.fill"
            color = .systemGreen
        case "no_reply":
            label = String(localized: "No reply")
            symbol = "minus.circle"
            color = .secondaryLabelColor
        case "error":
            label = String(localized: "Error")
            symbol = "exclamationmark.circle.fill"
            color = .systemRed
        case "skipped_budget":
            label = String(localized: "Skipped")
            symbol = "clock.badge.exclamationmark"
            color = .systemOrange
        default:
            return nil
        }
        let badge = NSStackView()
        badge.orientation = .horizontal
        badge.alignment = .centerY
        badge.spacing = 4
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            iv.contentTintColor = color
            badge.addArrangedSubview(iv)
        }
        let text = NSTextField(labelWithString: label)
        text.font = MacTypography.chatHeaderStatus
        text.textColor = color
        badge.addArrangedSubview(text)
        return badge
    }

    // MARK: - Shared UI Helpers

    private func makeCardContainer() -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.contentViewMargins = .zero
        box.cornerRadius = 12
        box.borderWidth = 1
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            box.fillColor = NSColor.controlBackgroundColor
            box.borderColor = NSColor.separatorColor.withAlphaComponent(0.5)
        }
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func makeRowDivider() -> NSView {
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        return sep
    }

    private func makeSectionHeader(_ title: String) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeKeyValueCard(rows: [(String, String)]) -> NSView {
        let card = makeCardContainer()
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .width
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        for (idx, item) in rows.enumerated() {
            if idx > 0 { list.addArrangedSubview(makeRowDivider()) }
            list.addArrangedSubview(makeKeyValueRow(label: item.0, value: item.1))
        }
        card.addSubview(list)
        pinEdges(list, to: card)
        return card
    }

    private func makeKeyValueRow(label: String, value: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        let left = NSTextField(labelWithString: label)
        left.font = MacTypography.body
        left.textColor = .labelColor
        left.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let right = NSTextField(labelWithString: value)
        right.font = MacTypography.body
        right.textColor = .secondaryLabelColor
        right.alignment = .right
        row.addArrangedSubview(left)
        row.addArrangedSubview(right)
        return row
    }

    private func makeEmptyStateCard(symbol: String, title: String, subtitle: String) -> NSView {
        let card = makeCardContainer()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 26, left: 20, bottom: 26, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 24, weight: .regular)
            iv.contentTintColor = .secondaryLabelColor
            stack.addArrangedSubview(iv)
        }
        let titleField = NSTextField(wrappingLabelWithString: title)
        titleField.font = MacTypography.header
        titleField.textColor = .labelColor
        titleField.alignment = .center
        stack.addArrangedSubview(titleField)

        let subField = NSTextField(wrappingLabelWithString: subtitle)
        subField.font = MacTypography.chatListDate
        subField.textColor = .secondaryLabelColor
        subField.alignment = .center
        stack.addArrangedSubview(subField)

        card.addSubview(stack)
        pinEdges(stack, to: card)
        return card
    }

    private func makeCenteredActionState(
        symbol: String,
        spinning: Bool,
        title: String,
        subtitle: String,
        buttonTitle: String?,
        buttonEnabled: Bool,
        action: @escaping () -> Void
    ) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 90, left: 32, bottom: 40, right: 32)

        if spinning {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .regular
            spinner.startAnimation(nil)
            stack.addArrangedSubview(spinner)
        } else if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 32, weight: .regular)
            iv.contentTintColor = .secondaryLabelColor
            stack.addArrangedSubview(iv)
        }

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        stack.addArrangedSubview(titleLabel)

        if !subtitle.isEmpty {
            let subLabel = NSTextField(wrappingLabelWithString: subtitle)
            subLabel.font = MacTypography.body
            subLabel.textColor = .secondaryLabelColor
            subLabel.alignment = .center
            stack.addArrangedSubview(subLabel)
        }

        if let buttonTitle {
            let button = BotConfigActionButton(title: buttonTitle, destructive: false, action: action)
            button.keyEquivalent = "\r"
            button.isEnabled = buttonEnabled
            stack.addArrangedSubview(button)
        }
        return stack
    }

    private func pinEdges(_ child: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }
}

// MARK: - Routine Editor Sheet

@MainActor
private final class BotConfigRoutineEditorController: NSViewController, NSTextViewDelegate {
    private enum ScheduleKind: Int, CaseIterable {
        case every
        case daily
        case weekdays

        var title: String {
            switch self {
            case .every: String(localized: "Interval")
            case .daily: String(localized: "Daily")
            case .weekdays: String(localized: "Weekdays")
            }
        }
    }

    private struct SaveAttempt: Equatable {
        let sentSeq: Int
        let baseRev: String
        let submittedPrompt: String?
        let submittedSpec: BotConfigRoutineScheduleSpec?
    }

    private static let intervalPresets: [Int] = [
        15, 30, 60, 120, 240, 360, 720, 1_440, 4_320, 10_080, 20_160, 43_200,
    ]

    private let accountId: Int
    private let messageId: Int
    private let routineId: String
    private let routineLabel: String
    private var baseRev: String?
    private let initialPrompt: String
    private let initialSpec: BotConfigRoutineScheduleSpec?
    private let canEditPrompt: Bool

    private var promptDraft: String
    private var scheduleKind: ScheduleKind
    private var intervalMinutes: Int
    private var dailyTime: Date
    private var timeZoneId: String
    private var scheduleTouched = false
    private var saveAttempt: SaveAttempt?
    private var saveError: String?
    private var lastObservedSeq = 0
    private var lastObservedError: String?
    private var loop: ObservationLoop?

    private var configStore: BotConfigStore { BotConfigStore.shared }
    private var targetKey: String { "routine:\(routineId)" }

    private let cancelButton = NSButton()
    private let saveButton = NSButton()
    private let saveSpinner = NSProgressIndicator()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let repeatsPopup = NSPopUpButton()
    private let intervalRow = NSStackView()
    private let intervalPopup = NSPopUpButton()
    private let timeRow = NSStackView()
    private let timePicker = NSDatePicker()
    private let tzRow = NSStackView()
    private let tzValueButton = NSButton()
    private let promptScroll = NSScrollView()
    private let promptTextView = NSTextView()
    private let promptFooter = NSTextField(wrappingLabelWithString: "")

    init(accountId: Int, messageId: Int, routine: BotConfigRoutine, detail: BotConfigRoutineDetail?) {
        self.accountId = accountId
        self.messageId = messageId
        self.routineId = routine.id
        self.routineLabel = routine.label

        let editablePrompt = detail?.editable == true
        let loadedPrompt = detail?.prompt ?? routine.summary ?? ""
        self.baseRev = detail?.rev ?? routine.rev
        self.initialPrompt = loadedPrompt
        self.initialSpec = routine.spec
        self.canEditPrompt = editablePrompt
        self.promptDraft = loadedPrompt

        let defaultTz = TimeZone.current.identifier
        switch routine.spec {
        case .every(let minutes):
            self.scheduleKind = .every
            self.intervalMinutes = min(43_200, max(15, minutes))
            self.dailyTime = Self.wallClockDate(hour: 8, minute: 0)
            self.timeZoneId = defaultTz
        case .daily(let days, let hour, let minute, let tz):
            self.scheduleKind = days == "weekdays" ? .weekdays : .daily
            self.intervalMinutes = 60
            self.dailyTime = Self.wallClockDate(hour: hour, minute: minute)
            self.timeZoneId = tz
        case nil:
            self.scheduleKind = .every
            self.intervalMinutes = 60
            self.dailyTime = Self.wallClockDate(hour: 8, minute: 0)
            self.timeZoneId = defaultTz
        }
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 460, height: 480)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit { loop?.cancel() }

    private static func wallClockDate(hour: Int, minute: Int) -> Date {
        var comps = DateComponents()
        comps.year = 2025
        comps.month = 1
        comps.day = 15
        comps.hour = hour
        comps.minute = minute
        return Calendar.current.date(from: comps) ?? Date()
    }

    private var intervalOptions: [Int] {
        var list = Self.intervalPresets
        if !list.contains(intervalMinutes) {
            list.append(intervalMinutes)
            list.sort()
        }
        return list
    }

    private var currentSpec: BotConfigRoutineScheduleSpec {
        switch scheduleKind {
        case .every:
            return .every(minutes: min(43_200, max(15, intervalMinutes)))
        case .daily, .weekdays:
            let comps = Calendar.current.dateComponents([.hour, .minute], from: dailyTime)
            return .daily(
                days: scheduleKind == .weekdays ? "weekdays" : "all",
                hour: comps.hour ?? 8,
                minute: comps.minute ?? 0,
                tz: timeZoneId
            )
        }
    }

    private var promptToSend: String? {
        guard canEditPrompt else { return nil }
        let trimmed = promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return trimmed
    }

    private var specToSend: BotConfigRoutineScheduleSpec? {
        if let initialSpec {
            return currentSpec != initialSpec ? currentSpec : nil
        }
        return scheduleTouched ? currentSpec : nil
    }

    private var isSaving: Bool { saveAttempt != nil }
    private var isDirty: Bool { promptToSend != nil || specToSend != nil }

    private var liveSnapshot: BotConfigSnapshot? {
        configStore.state(accountId: accountId, messageId: messageId)?.snapshot
    }

    private var trimmedPromptCount: Int {
        promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    private var canSave: Bool {
        guard !isSaving, let snap = liveSnapshot, snap.state == .open, let baseRev else { return false }
        let p = promptToSend
        let s = specToSend
        guard p != nil || s != nil else { return false }
        if let p {
            let count = p.unicodeScalars.count
            guard count >= 1 && count <= BotConfigReducer.maxRoutinePromptCodePoints else { return false }
        }
        return BotConfigReducer.encodeAction(
            .updateRoutine(seq: snap.seq, id: routineId, baseRev: baseRev, prompt: p, spec: s),
            summary: String(localized: "Updated \(routineLabel)"),
            snapshot: snap
        ) != nil
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 480))

        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.title = String(localized: "Cancel")
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: String(localized: "Edit routine"))
        title.font = MacTypography.header
        title.translatesAutoresizingMaskIntoConstraints = false

        saveButton.title = String(localized: "Save")
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(savePressed)
        saveButton.translatesAutoresizingMaskIntoConstraints = false

        saveSpinner.style = .spinning
        saveSpinner.controlSize = .small
        saveSpinner.isDisplayedWhenStopped = false
        saveSpinner.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(cancelButton)
        topBar.addSubview(title)
        topBar.addSubview(saveButton)
        topBar.addSubview(saveSpinner)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        let form = NSStackView()
        form.orientation = .vertical
        form.alignment = .width
        form.spacing = 12
        form.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 20, right: 20)
        form.translatesAutoresizingMaskIntoConstraints = false

        errorLabel.font = MacTypography.chatListDate
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        form.addArrangedSubview(errorLabel)

        let scheduleHeader = NSTextField(labelWithString: String(localized: "Schedule"))
        scheduleHeader.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        scheduleHeader.textColor = .secondaryLabelColor
        form.addArrangedSubview(scheduleHeader)

        for kind in ScheduleKind.allCases {
            repeatsPopup.addItem(withTitle: kind.title)
        }
        repeatsPopup.selectItem(at: scheduleKind.rawValue)
        repeatsPopup.target = self
        repeatsPopup.action = #selector(repeatsChanged)
        form.addArrangedSubview(makeFormRow(label: String(localized: "Repeats"), control: repeatsPopup))

        for mins in intervalOptions {
            intervalPopup.addItem(withTitle: BotConfigFormatting.formatInterval(mins))
        }
        if let idx = intervalOptions.firstIndex(of: intervalMinutes) {
            intervalPopup.selectItem(at: idx)
        }
        intervalPopup.target = self
        intervalPopup.action = #selector(intervalChanged)
        intervalRow.orientation = .horizontal
        intervalRow.alignment = .centerY
        configureRow(intervalRow, label: String(localized: "Every"), control: intervalPopup)
        form.addArrangedSubview(intervalRow)

        timePicker.datePickerStyle = .textFieldAndStepper
        timePicker.datePickerElements = .hourMinute
        timePicker.dateValue = dailyTime
        timePicker.target = self
        timePicker.action = #selector(timeChanged)
        timeRow.orientation = .horizontal
        timeRow.alignment = .centerY
        configureRow(timeRow, label: String(localized: "Time"), control: timePicker)
        form.addArrangedSubview(timeRow)

        tzValueButton.bezelStyle = .rounded
        tzValueButton.target = self
        tzValueButton.action = #selector(pickTimeZone)
        tzRow.orientation = .horizontal
        tzRow.alignment = .centerY
        configureRow(tzRow, label: String(localized: "Time zone"), control: tzValueButton)
        form.addArrangedSubview(tzRow)

        let instrHeader = NSTextField(labelWithString: String(localized: "Instruction"))
        instrHeader.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        instrHeader.textColor = .secondaryLabelColor
        form.addArrangedSubview(instrHeader)

        promptTextView.isRichText = false
        promptTextView.isEditable = canEditPrompt
        promptTextView.isSelectable = true
        promptTextView.font = MacTypography.body
        promptTextView.textColor = canEditPrompt ? .labelColor : .secondaryLabelColor
        promptTextView.string = promptDraft
        promptTextView.delegate = self
        promptTextView.isVerticallyResizable = true
        promptTextView.isHorizontallyResizable = false
        promptTextView.textContainerInset = NSSize(width: 6, height: 8)
        promptTextView.textContainer?.widthTracksTextView = true

        promptScroll.documentView = promptTextView
        promptScroll.hasVerticalScroller = true
        promptScroll.autohidesScrollers = true
        promptScroll.borderType = .bezelBorder
        promptScroll.translatesAutoresizingMaskIntoConstraints = false
        promptScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        form.addArrangedSubview(promptScroll)

        promptFooter.font = MacTypography.chatHeaderStatus
        promptFooter.textColor = .secondaryLabelColor
        form.addArrangedSubview(promptFooter)

        root.addSubview(topBar)
        root.addSubview(sep)
        root.addSubview(form)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 48),

            cancelButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 16),
            cancelButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            title.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            title.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            saveButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -16),
            saveButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            saveSpinner.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -18),
            saveSpinner.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            sep.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            form.topAnchor.constraint(equalTo: sep.bottomAnchor),
            form.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            form.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        view = root
        updateControls()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lastObservedSeq = liveSnapshot?.seq ?? 0
        loop = ObservationLoop { [weak self] in self?.handleStoreChange() }
    }

    private func makeFormRow(label: String, control: NSView) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        configureRow(row, label: label, control: control)
        return row
    }

    private func configureRow(_ row: NSStackView, label: String, control: NSView) {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = MacTypography.body
        lbl.textColor = .labelColor
        lbl.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(lbl)
        row.addArrangedSubview(control)
    }

    private func handleStoreChange() {
        let seq = liveSnapshot?.seq ?? 0
        if seq != lastObservedSeq {
            lastObservedSeq = seq
            if let attempt = saveAttempt, seq > attempt.sentSeq, let snap = liveSnapshot {
                saveAttempt = nil
                let updatedRoutine = snap.routines.first(where: { $0.id == routineId })
                let updatedDetail = snap.routineDetail?.id == routineId ? snap.routineDetail : nil
                let currentRev = updatedDetail?.rev ?? updatedRoutine?.rev
                let notice = snap.notice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let looksLikeFailure = BotConfigFormatting.noticeIndicatesError(notice)

                let specMatches = attempt.submittedSpec == nil || updatedRoutine?.spec == attempt.submittedSpec
                let promptMatches: Bool
                if let submittedPrompt = attempt.submittedPrompt {
                    if let returnedPrompt = updatedDetail?.prompt.trimmingCharacters(in: .whitespacesAndNewlines) {
                        promptMatches = returnedPrompt == submittedPrompt
                    } else {
                        promptMatches = currentRev != nil && currentRev != attempt.baseRev
                    }
                } else {
                    promptMatches = true
                }

                if !looksLikeFailure && specMatches && promptMatches {
                    dismiss(nil)
                    return
                } else {
                    if let currentRev { baseRev = currentRev }
                    saveError = notice.isEmpty ? String(localized: "Could not save routine.") : notice
                }
            }
        }
        let err = configStore.error(accountId: accountId, messageId: messageId, target: targetKey)
        if err != lastObservedError {
            lastObservedError = err
            if let err, saveAttempt != nil {
                saveAttempt = nil
                saveError = err
            }
        }
        updateControls()
    }

    private func updateControls() {
        intervalRow.isHidden = scheduleKind != .every
        timeRow.isHidden = scheduleKind == .every
        tzRow.isHidden = scheduleKind == .every
        tzValueButton.title = BotConfigFormatting.localizedTimeZoneName(timeZoneId)

        errorLabel.stringValue = saveError ?? ""
        errorLabel.isHidden = saveError == nil

        let disabled = isSaving
        repeatsPopup.isEnabled = !disabled
        intervalPopup.isEnabled = !disabled
        timePicker.isEnabled = !disabled
        tzValueButton.isEnabled = !disabled
        promptTextView.isEditable = canEditPrompt && !disabled
        cancelButton.isEnabled = !disabled

        saveButton.isHidden = isSaving
        saveButton.isEnabled = canSave
        if isSaving {
            saveSpinner.startAnimation(nil)
        } else {
            saveSpinner.stopAnimation(nil)
        }

        if !canEditPrompt {
            promptFooter.stringValue = String(
                localized: "The full instruction wasn't loaded, so only the schedule can be changed right now.")
            promptFooter.textColor = .secondaryLabelColor
            promptFooter.isHidden = false
        } else if trimmedPromptCount >= Int(Double(BotConfigReducer.maxRoutinePromptCodePoints) * 0.8) {
            promptFooter.stringValue = String(
                localized: "\(trimmedPromptCount) of \(BotConfigReducer.maxRoutinePromptCodePoints) characters")
            promptFooter.textColor =
                trimmedPromptCount > BotConfigReducer.maxRoutinePromptCodePoints ? .systemRed : .secondaryLabelColor
            promptFooter.isHidden = false
        } else {
            promptFooter.isHidden = true
        }
    }

    func textDidChange(_ notification: Notification) {
        promptDraft = promptTextView.string
        updateControls()
    }

    @objc private func repeatsChanged() {
        if let kind = ScheduleKind(rawValue: repeatsPopup.indexOfSelectedItem) {
            scheduleKind = kind
            scheduleTouched = true
            updateControls()
        }
    }

    @objc private func intervalChanged() {
        let idx = intervalPopup.indexOfSelectedItem
        if intervalOptions.indices.contains(idx) {
            intervalMinutes = intervalOptions[idx]
            scheduleTouched = true
            updateControls()
        }
    }

    @objc private func timeChanged() {
        dailyTime = timePicker.dateValue
        scheduleTouched = true
        updateControls()
    }

    @objc private func pickTimeZone() {
        let picker = BotConfigTimeZonePickerController(selected: timeZoneId) { [weak self] picked in
            guard let self else { return }
            timeZoneId = picked
            scheduleTouched = true
            updateControls()
        }
        presentAsSheet(picker)
    }

    @objc private func cancelPressed() {
        if isDirty, let window = view.window {
            let alert = NSAlert()
            alert.messageText = String(localized: "Discard changes?")
            alert.addButton(withTitle: String(localized: "Discard changes")).hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.dismiss(nil) }
            }
        } else {
            dismiss(nil)
        }
    }

    @objc private func savePressed() {
        guard let snap = liveSnapshot, let baseRev else { return }
        saveError = nil
        configStore.clearError(accountId: accountId, messageId: messageId, target: targetKey)
        let seq = snap.seq
        let promptArg = promptToSend
        let specArg = specToSend
        saveAttempt = SaveAttempt(
            sentSeq: seq, baseRev: baseRev, submittedPrompt: promptArg, submittedSpec: specArg)
        updateControls()

        Task { [weak self] in
            guard let self else { return }
            let ok = await configStore.sendAction(
                .updateRoutine(seq: seq, id: routineId, baseRev: baseRev, prompt: promptArg, spec: specArg),
                summary: String(localized: "Updated \(routineLabel)"),
                accountId: accountId,
                messageId: messageId
            )
            if !ok {
                saveAttempt = nil
                saveError =
                    configStore.error(accountId: accountId, messageId: messageId, target: targetKey)
                    ?? String(localized: "Could not save routine.")
                updateControls()
            }
        }
    }
}

// MARK: - Searchable Time Zone Picker

@MainActor
private final class BotConfigTimeZonePickerController: NSViewController, NSSearchFieldDelegate, NSTableViewDataSource,
    NSTableViewDelegate
{
    private var selectedId: String
    private let onSelect: (String) -> Void
    private var filtered: [String] = []

    private let searchField = NSSearchField()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()

    init(selected: String, onSelect: @escaping (String) -> Void) {
        self.selectedId = selected
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 400, height: 460)
        rebuildFilter(query: "")
    }

    required init?(coder: NSCoder) { nil }

    private func rebuildFilter(query: String) {
        let current = TimeZone.current.identifier
        let all = TimeZone.knownTimeZoneIdentifiers
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches: [String]
        if trimmed.isEmpty {
            matches = all
        } else {
            matches = all.filter { id in
                id.lowercased().contains(trimmed)
                    || BotConfigFormatting.localizedTimeZoneName(id).lowercased().contains(trimmed)
            }
        }
        if matches.contains(current) {
            filtered = [current] + matches.filter { $0 != current }
        } else {
            filtered = matches
        }
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 460))

        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        let closeBtn = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(closePressed))
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: String(localized: "Time zone"))
        title.font = MacTypography.header
        title.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(closeBtn)
        topBar.addSubview(title)

        searchField.placeholderString = String(localized: "Search time zones")
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: .init("tz"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 44
        tableView.style = .inset
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topBar)
        root.addSubview(searchField)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),
            closeBtn.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 14),
            closeBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            title.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            title.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            searchField.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        view = root
    }

    func controlTextDidChange(_ obj: Notification) {
        rebuildFilter(query: searchField.stringValue)
        tableView.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = filtered[row]
        let cellId = NSUserInterfaceItemIdentifier("tzCell")
        let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? BotConfigTimeZoneCell) ?? BotConfigTimeZoneCell()
        cell.identifier = cellId
        cell.configure(
            name: BotConfigFormatting.localizedTimeZoneName(id),
            identifier: id,
            selected: id == selectedId
        )
        return cell
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard filtered.indices.contains(row) else { return }
        onSelect(filtered[row])
        dismiss(nil)
    }

    @objc private func closePressed() { dismiss(nil) }
}

@MainActor
private final class BotConfigTimeZoneCell: NSTableCellView {
    private let nameLabel = NSTextField(labelWithString: "")
    private let idLabel = NSTextField(labelWithString: "")
    private let check = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        nameLabel.font = MacTypography.body
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        idLabel.font = MacTypography.chatHeaderStatus
        idLabel.textColor = .secondaryLabelColor
        idLabel.lineBreakMode = .byTruncatingTail
        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        check.contentTintColor = .controlAccentColor
        check.translatesAutoresizingMaskIntoConstraints = false

        let labels = NSStackView(views: [nameLabel, idLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        labels.translatesAutoresizingMaskIntoConstraints = false

        addSubview(labels)
        addSubview(check)
        NSLayoutConstraint.activate([
            labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            check.leadingAnchor.constraint(greaterThanOrEqualTo: labels.trailingAnchor, constant: 8),
            check.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            check.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(name: String, identifier: String, selected: Bool) {
        nameLabel.stringValue = name
        idLabel.stringValue = identifier
        check.isHidden = !selected
    }
}

// MARK: - Document Editor View

@MainActor
private final class BotConfigDocumentEditorView: NSView, NSTextViewDelegate {
    var onTextChange: ((String) -> Void)?
    var onKeepMyVersion: (() -> Void)?
    var onUseBotVersion: (() -> Void)?

    private let errorBanner = NSBox()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let keepButton = NSButton()
    private let useBotButton = NSButton()
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let footerBar = NSView()
    private let counterLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        errorBanner.boxType = .custom
        errorBanner.titlePosition = .noTitle
        errorBanner.borderWidth = 0
        errorBanner.isHidden = true
        errorLabel.font = MacTypography.chatListDate
        errorLabel.textColor = .systemRed
        keepButton.title = String(localized: "Keep my version")
        keepButton.bezelStyle = .rounded
        keepButton.controlSize = .small
        keepButton.target = self
        keepButton.action = #selector(keepPressed)
        useBotButton.title = String(localized: "Use bot's version")
        useBotButton.bezelStyle = .rounded
        useBotButton.controlSize = .small
        useBotButton.target = self
        useBotButton.action = #selector(useBotPressed)

        let btnRow = NSStackView(views: [keepButton, useBotButton])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        let bannerStack = NSStackView(views: [errorLabel, btnRow])
        bannerStack.orientation = .vertical
        bannerStack.alignment = .leading
        bannerStack.spacing = 6
        bannerStack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.contentView?.addSubview(bannerStack)
        if let content = errorBanner.contentView {
            NSLayoutConstraint.activate([
                bannerStack.topAnchor.constraint(equalTo: content.topAnchor),
                bannerStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                bannerStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                bannerStack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }

        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = MacTypography.body
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true

        counterLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        counterLabel.translatesAutoresizingMaskIntoConstraints = false
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        footerBar.isHidden = true
        footerBar.addSubview(counterLabel)
        NSLayoutConstraint.activate([
            counterLabel.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 16),
            counterLabel.topAnchor.constraint(equalTo: footerBar.topAnchor, constant: 6),
            counterLabel.bottomAnchor.constraint(equalTo: footerBar.bottomAnchor, constant: -6),
        ])

        stack.addArrangedSubview(errorBanner)
        stack.addArrangedSubview(scrollView)
        stack.addArrangedSubview(footerBar)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyAppearance()
    }

    required init?(coder: NSCoder) { nil }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            errorBanner.fillColor = NSColor.systemRed.withAlphaComponent(0.1)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func setText(_ text: String) {
        if textView.string != text {
            textView.string = text
        }
    }

    func update(error: String?, isSaving: Bool, canKeepVersion: Bool, counterText: String?, isOverLimit: Bool) {
        errorBanner.isHidden = error == nil
        errorLabel.stringValue = error ?? ""
        keepButton.isEnabled = canKeepVersion
        useBotButton.isEnabled = !isSaving
        textView.isEditable = !isSaving
        footerBar.isHidden = counterText == nil
        counterLabel.stringValue = counterText ?? ""
        counterLabel.textColor = isOverLimit ? .systemRed : .secondaryLabelColor
    }

    func textDidChange(_ notification: Notification) {
        onTextChange?(textView.string)
    }

    @objc private func keepPressed() { onKeepMyVersion?() }
    @objc private func useBotPressed() { onUseBotVersion?() }
}

// MARK: - Small Reusable AppKit Controls

@MainActor
private final class BotConfigSheetRootView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

@MainActor
private final class BotConfigGradientCard: NSView {
    private let gradient = CAGradientLayer()
    private let colors: [NSColor]
    var onTap: (() -> Void)?

    init(
        title: String,
        subtitle: String,
        preview: String?,
        symbol: String,
        readOnly: Bool,
        pending: Bool,
        colors: [NSColor],
        minHeight: CGFloat
    ) {
        self.colors = colors
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        gradient.colors = colors.map(\.cgColor)
        layer?.insertSublayer(gradient, at: 0)

        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6
        let titleField = NSTextField(labelWithString: title)
        let heavy = NSFont.systemFont(ofSize: 16, weight: .heavy)
        titleField.font = heavy.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 16) } ?? heavy
        titleField.textColor = .white
        topRow.addArrangedSubview(titleField)
        if readOnly,
            let lockImg = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: String(localized: "Read only"))
        {
            let lock = NSImageView(image: lockImg)
            lock.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            lock.contentTintColor = NSColor.white.withAlphaComponent(0.85)
            topRow.addArrangedSubview(lock)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topRow.addArrangedSubview(spacer)
        if pending {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            topRow.addArrangedSubview(spinner)
        }
        stack.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true

        let subField = NSTextField(labelWithString: subtitle.uppercased())
        subField.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        subField.textColor = NSColor.white.withAlphaComponent(0.85)
        subField.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(subField)

        let vSpacer = NSView()
        vSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        stack.addArrangedSubview(vSpacer)

        let bottomRow = NSStackView()
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .bottom
        bottomRow.spacing = 8
        if let preview {
            let previewLabel = NSTextField(wrappingLabelWithString: preview)
            previewLabel.font = MacTypography.chatHeaderStatus
            previewLabel.textColor = NSColor.white.withAlphaComponent(0.9)
            previewLabel.maximumNumberOfLines = 2
            previewLabel.lineBreakMode = .byTruncatingTail
            previewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            bottomRow.addArrangedSubview(previewLabel)
        } else {
            let gap = NSView()
            gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
            bottomRow.addArrangedSubview(gap)
        }
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.symbolConfiguration = .init(pointSize: 18, weight: .regular)
            iv.contentTintColor = NSColor.white.withAlphaComponent(0.9)
            bottomRow.addArrangedSubview(iv)
        }
        stack.addArrangedSubview(bottomRow)
        bottomRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title), \(subtitle)")
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap?()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func accessibilityPerformPress() -> Bool {
        onTap?()
        return true
    }
}

@MainActor
private final class BotConfigClickableRowView: NSView {
    var onClick: (() -> Void)?

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

@MainActor
private final class BotConfigSwitch: NSSwitch {
    private let onToggle: (Bool) -> Void

    init(isOn: Bool, isEnabled: Bool, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        state = isOn ? .on : .off
        self.isEnabled = isEnabled
        controlSize = .small
        target = self
        action = #selector(changed)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func changed() {
        onToggle(state == .on)
    }
}

@MainActor
private final class BotConfigPopUpButton: NSPopUpButton {
    private let optionValues: [String]
    private let onChange: (String) -> Void

    init(options: [String], labels: [String], selected: String, isEnabled: Bool, onChange: @escaping (String) -> Void) {
        self.optionValues = options
        self.onChange = onChange
        super.init(frame: .zero, pullsDown: false)
        for label in labels {
            addItem(withTitle: label)
        }
        if let idx = options.firstIndex(of: selected) {
            selectItem(at: idx)
        }
        self.isEnabled = isEnabled
        target = self
        action = #selector(changed)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func changed() {
        let idx = indexOfSelectedItem
        if optionValues.indices.contains(idx) {
            onChange(optionValues[idx])
        }
    }
}

@MainActor
private final class BotConfigActionButton: NSButton {
    private let handler: () -> Void

    init(title: String, destructive: Bool, action: @escaping () -> Void) {
        self.handler = action
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        controlSize = .regular
        if destructive {
            contentTintColor = .systemRed
        }
        target = self
        self.action = #selector(pressed)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func pressed() { handler() }
}

// MARK: - Formatting Helpers

private enum BotConfigFormatting {
    static func documentTitle(for doc: BotConfigDocument) -> String {
        switch doc.id {
        case "soul": String(localized: "Personality")
        case "memory": String(localized: "Memory")
        case "rules": String(localized: "Rules")
        default: doc.name
        }
    }

    static func documentDescription(for doc: BotConfigDocument) -> String {
        switch doc.id {
        case "soul":
            String(localized: "Defines how the bot speaks and behaves.")
        case "memory":
            String(localized: "Stores what the bot remembers about you across chats.")
        case "rules":
            String(localized: "Defines boundaries and guidelines the bot follows.")
        default:
            String(localized: "Configuration document shared by this bot.")
        }
    }

    static func documentPreview(_ content: String) -> String? {
        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "-*• "))
            guard !cleaned.isEmpty, !cleaned.hasSuffix(":") else { continue }
            return cleaned
        }
        return nil
    }

    static func renderedMarkdown(_ markdown: String) -> AttributedString {
        if var attributed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            // Strip link attributes so bot-supplied Markdown cannot disguise clickable URLs or custom schemes.
            for run in attributed.runs where run.link != nil {
                attributed[run.range].link = nil
            }
            return attributed
        }
        return AttributedString(markdown)
    }

    static func formatInterval(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))
    }

    static func scheduleLabel(for routine: BotConfigRoutine) -> String? {
        if let spec = routine.spec {
            switch spec {
            case .every(let minutes):
                return String(localized: "Every \(formatInterval(minutes))")
            case .daily(let days, let hour, let minute, _):
                var comps = DateComponents()
                comps.hour = hour
                comps.minute = minute
                let date = Calendar.current.date(from: comps) ?? Date()
                let timeString = date.formatted(date: .omitted, time: .shortened)
                if days == "weekdays" {
                    return String(localized: "Weekdays at \(timeString)")
                }
                return String(localized: "Daily at \(timeString)")
            }
        }
        return routine.schedule
    }

    static func localizedTimeZoneName(_ identifier: String) -> String {
        guard let tz = TimeZone(identifier: identifier) else { return identifier }
        if let name = tz.localizedName(for: .generic, locale: .current) {
            return name
        }
        return identifier.replacingOccurrences(of: "_", with: " ")
    }

    static func noticeIndicatesError(_ notice: String) -> Bool {
        let lower = notice.lowercased()
        if lower.hasPrefix("saved ") || lower.hasPrefix("enabled ") || lower.hasPrefix("paused ") {
            return false
        }
        let errorHints = [
            "conflict", "changed", "stale", "error", "failed", "could not", "couldn't", "invalid", "rejected",
            "too large", "read-only", "readonly", "not found", "conflicte", "fallat",
        ]
        return errorHints.contains { lower.contains($0) }
    }

    static func parseISO(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    static func shortDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    static func relativeOrDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
