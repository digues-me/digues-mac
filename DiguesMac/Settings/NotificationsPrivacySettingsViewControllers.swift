import AppKit
import Chatmail
import UserNotifications

// MARK: - Notifications Settings Tab

@MainActor
final class NotificationsSettingsViewController: NSViewController {
    private let model: AppModel?
    private let onBadgePreferenceChanged: (() -> Void)?

    private let permissionLabel = NSTextField(labelWithString: "")
    private let permissionButton = NSButton()
    private let enabledCheck = NSButton(
        checkboxWithTitle: String(localized: "Show notifications for incoming messages"), target: nil, action: nil)
    private let previewCheck = NSButton(checkboxWithTitle: String(localized: "Show message preview"), target: nil, action: nil)
    private let lockedLabel = NSTextField(labelWithString: String(localized: "Locked Chats"))
    private let lockedPopup = NSPopUpButton()
    private let lockedNote = NSTextField(wrappingLabelWithString: "")
    private let soundCheck = NSButton(checkboxWithTitle: String(localized: "Play notification sound"), target: nil, action: nil)
    private let badgeCheck = NSButton(
        checkboxWithTitle: String(localized: "Show unread count on Dock icon"), target: nil, action: nil)
    private var currentAuthStatus: UNAuthorizationStatus = .notDetermined
    private var updatingLockedLevel = false
    private var updatingShowsPreview = false

    init(model: AppModel? = nil, onBadgePreferenceChanged: (() -> Void)? = nil) {
        self.model = model
        self.onBadgePreferenceChanged = onBadgePreferenceChanged
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 540, height: 330)
        NotificationCenter.default.addObserver(
            self, selector: #selector(lockPreferencesChanged), name: ChatLockPreferences.didChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        NotificationCenter.default.removeObserver(self, name: ChatLockPreferences.didChangeNotification, object: nil)
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))

        permissionLabel.font = MacTypography.body
        permissionLabel.textColor = .secondaryLabelColor

        permissionButton.bezelStyle = .push
        permissionButton.isHidden = true
        permissionButton.target = self
        permissionButton.action = #selector(permissionButtonTapped)

        let permissionRow = NSStackView(views: [permissionLabel, NSView(), permissionButton])
        permissionRow.orientation = .horizontal
        permissionRow.alignment = .centerY

        let divider = NSBox()
        divider.boxType = .separator

        enabledCheck.target = self
        enabledCheck.action = #selector(enabledChanged)
        previewCheck.target = self
        previewCheck.action = #selector(previewChanged)
        lockedLabel.font = MacTypography.body
        lockedLabel.textColor = .labelColor
        lockedPopup.target = self
        lockedPopup.action = #selector(lockedLevelChanged)
        for level in LockedChatNotificationLevel.allCases.reversed() {
            let item = NSMenuItem(title: level.localizedTitle, action: nil, keyEquivalent: "")
            item.representedObject = level.rawValue
            lockedPopup.menu?.addItem(item)
        }
        let lockedRow = NSStackView(views: [lockedLabel, lockedPopup])
        lockedRow.orientation = .horizontal
        lockedRow.alignment = .centerY
        lockedRow.spacing = 10
        lockedNote.font = .systemFont(ofSize: 11)
        lockedNote.textColor = .secondaryLabelColor
        soundCheck.target = self
        soundCheck.action = #selector(soundChanged)
        badgeCheck.target = self
        badgeCheck.action = #selector(badgeChanged)

        let note = NSTextField(
            wrappingLabelWithString: String(
                localized: "Muted chats stay silent and are excluded from the Dock badge."))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            permissionRow, divider, enabledCheck, previewCheck, lockedRow, lockedNote, soundCheck, badgeCheck, note,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(4, after: lockedRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -24),
            permissionRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            lockedNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        view = root
        syncControls()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        syncControls()
        refreshPermissionStatus()
    }

    private func syncControls() {
        let enabled = NotificationPreferences.isEnabled()
        let showsPreview = NotificationPreferences.showsPreview()
        enabledCheck.state = enabled ? .on : .off
        previewCheck.state = showsPreview ? .on : .off
        soundCheck.state = NotificationPreferences.playsSound() ? .on : .off
        badgeCheck.state = NotificationPreferences.showsBadge() ? .on : .off
        previewCheck.isEnabled = enabled && !updatingShowsPreview
        soundCheck.isEnabled = enabled
        let shownLevel = showsPreview ? ChatLockPreferences.defaultNotificationLevel() : .hidden
        if let idx = lockedPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == shownLevel.rawValue }) {
            lockedPopup.selectItem(at: idx)
        }
        lockedPopup.isEnabled = enabled && showsPreview && !updatingLockedLevel
        lockedNote.stringValue =
            showsPreview
            ? String(localized: "You can change this for each locked chat in its info")
            : String(localized: "Locked chats show no details while Show Preview is off")
    }

    @objc nonisolated private func lockPreferencesChanged() {
        Task { @MainActor [weak self] in self?.syncControls() }
    }

    private func refreshPermissionStatus() {
        guard AppModel.supportsUserNotifications else {
            permissionLabel.stringValue = String(localized: "System notifications require the app bundle.")
            permissionButton.isHidden = true
            return
        }
        Task { [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard let self else { return }
            self.currentAuthStatus = settings.authorizationStatus
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self.permissionLabel.stringValue = String(localized: "Notifications are allowed in System Settings.")
                self.permissionButton.title = String(localized: "System Settings…")
                self.permissionButton.isHidden = false
            case .denied:
                self.permissionLabel.stringValue = String(localized: "Notifications are turned off in System Settings.")
                self.permissionButton.title = String(localized: "Open System Settings…")
                self.permissionButton.isHidden = false
            case .notDetermined:
                self.permissionLabel.stringValue = String(localized: "Notification permission has not been granted yet.")
                self.permissionButton.title = String(localized: "Allow Notifications")
                self.permissionButton.isHidden = false
            @unknown default:
                self.permissionButton.isHidden = true
            }
        }
    }

    @objc private func permissionButtonTapped() {
        if currentAuthStatus == .notDetermined {
            Task { [weak self] in
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                self?.refreshPermissionStatus()
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            SystemActions.open(url)
        }
    }

    @objc private func enabledChanged() {
        NotificationPreferences.setEnabled(enabledCheck.state == .on)
        syncControls()
    }

    @objc private func previewChanged() {
        let target = previewCheck.state == .on
        guard let model else {
            NotificationPreferences.setShowsPreview(target)
            syncControls()
            return
        }
        guard !updatingShowsPreview else {
            syncControls()
            return
        }
        updatingShowsPreview = true
        previewCheck.isEnabled = false
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.updatingShowsPreview = false
                self.syncControls()
            }
            _ = await model.setNotificationPreviewsEnabled(target)
        }
    }

    @objc private func lockedLevelChanged() {
        guard let raw = lockedPopup.selectedItem?.representedObject as? String,
            let level = LockedChatNotificationLevel(rawValue: raw)
        else { return }
        guard let model else {
            ChatLockPreferences.setDefaultNotificationLevel(level)
            syncControls()
            return
        }
        guard !updatingLockedLevel else {
            syncControls()
            return
        }
        updatingLockedLevel = true
        lockedPopup.isEnabled = false
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.updatingLockedLevel = false
                self.syncControls()
            }
            _ = await model.setLockedChatsNotificationLevel(level)
        }
    }

    @objc private func soundChanged() {
        NotificationPreferences.setPlaysSound(soundCheck.state == .on)
    }

    @objc private func badgeChanged() {
        NotificationPreferences.setShowsBadge(badgeCheck.state == .on)
        onBadgePreferenceChanged?()
    }
}

// MARK: - Privacy Settings Tab

@MainActor
final class PrivacySettingsViewController: NSViewController {
    private let model: AppModel
    private var phaseLoop: ObservationLoop?
    private var lockSyncLoop: ObservationLoop?
    private var lockSessionToken: UUID?
    private var loadTask: Task<Void, Never>?
    private var readReceiptsTask: Task<Void, Never>?
    private var loadedAccountId: Int?
    /// Last successfully read core value; nil until read so a failed read is never saved back.
    private var loadedReadReceipts: Bool?

    private let lockTimeoutLabel = NSTextField(labelWithString: String(localized: "Lock Chats After"))
    private let lockTimeoutPopup = NSPopUpButton()
    private let lockTimeoutNote = NSTextField(
        wrappingLabelWithString: String(
            localized: "Locked chats stay unlocked until this time passes, or until your Mac sleeps or locks."))
    private lazy var lockICloudCheck = NSButton(
        checkboxWithTitle: String(localized: "Sync locked chats with iCloud Drive"), target: self,
        action: #selector(lockICloudToggled))
    private let lockICloudNote = NSTextField(wrappingLabelWithString: "")

    private var filterDownload: Task<Void, Never>?
    private lazy var filterButton = NSButton(
        title: String(localized: "Custom filter list"), target: self, action: #selector(editFilter))
    private lazy var cleanLinksCheck = NSButton(
        checkboxWithTitle: String(localized: "Remove tracking from pasted links"), target: self,
        action: #selector(cleanLinksToggled))
    private lazy var cleanReceivedLinksCheck = NSButton(
        checkboxWithTitle: String(localized: "Received Links"), target: self,
        action: #selector(cleanReceivedLinksToggled))
    private let cleanReceivedLinksNote = NSTextField(
        wrappingLabelWithString: String(localized: "Cleans links in messages you receive"))
    private let readReceiptsCheck = NSButton(checkboxWithTitle: String(localized: "Send read receipts"), target: nil, action: nil)
    private let readReceiptsNote = NSTextField(
        wrappingLabelWithString: String(localized: "Let contacts know when you have read their messages."))
    private let linkPreviewsCheck = NSButton(
        checkboxWithTitle: String(localized: "Load Missing Previews"), target: nil, action: nil)
    private let linkPreviewsNote = NSTextField(
        wrappingLabelWithString: String(
            localized:
                "Previews are generated on this device. To build one, Digues contacts the linked website, which can see your IP address."
        ))
    private let statusLabel = NSTextField(labelWithString: "")

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 540, height: 500)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        phaseLoop?.cancel()
        lockSyncLoop?.cancel()
        if let lockSessionToken { MacChatLockSession.shared.removeStateObserver(lockSessionToken) }
        loadTask?.cancel()
        readReceiptsTask?.cancel()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))

        readReceiptsCheck.target = self
        readReceiptsCheck.action = #selector(readReceiptsToggled)
        readReceiptsCheck.isEnabled = false
        readReceiptsNote.font = .systemFont(ofSize: 11)
        readReceiptsNote.textColor = .secondaryLabelColor

        linkPreviewsCheck.target = self
        linkPreviewsCheck.action = #selector(linkPreviewsToggled)
        linkPreviewsNote.font = .systemFont(ofSize: 11)
        linkPreviewsNote.textColor = .secondaryLabelColor

        let sends = SettingsToggle(
            String(localized: "Send Link Previews"),
            on: UserDefaults.standard.object(forKey: LinkPreviewStore.sendEnabledKey) as? Bool ?? true
        ) { on in
            UserDefaults.standard.set(on, forKey: LinkPreviewStore.sendEnabledKey)
            if !on { LinkPreviewStore.cancelAll() }
        }
        let hidden = SettingsToggle(
            String(localized: "Hide in App Switcher"), on: UserDefaults.standard.bool(forKey: MacPrivacyCover.key)
        ) { on in
            UserDefaults.standard.set(on, forKey: MacPrivacyCover.key)
        }
        let relay = SettingsToggle(
            String(localized: "Always Relay Calls"), on: UserDefaults.standard.bool(forKey: CallConnection.relayOnlyKey)
        ) { on in
            UserDefaults.standard.set(on, forKey: CallConnection.relayOnlyKey)
        }
        let cleanRow = NSStackView(views: [cleanLinksCheck, filterButton])
        cleanRow.spacing = 8
        cleanReceivedLinksNote.font = .systemFont(ofSize: 11)
        cleanReceivedLinksNote.textColor = .secondaryLabelColor
        lockTimeoutLabel.font = MacTypography.body
        lockTimeoutLabel.textColor = .labelColor
        lockTimeoutPopup.target = self
        lockTimeoutPopup.action = #selector(lockTimeoutChanged)
        lockTimeoutPopup.setAccessibilityLabel(String(localized: "Lock Chats After"))
        for option in MacChatLockTimeout.allCases {
            let item = NSMenuItem(title: option.localizedTitle, action: nil, keyEquivalent: "")
            item.representedObject = option.rawValue
            lockTimeoutPopup.menu?.addItem(item)
        }
        let lockTimeoutRow = NSStackView(views: [lockTimeoutLabel, lockTimeoutPopup])
        lockTimeoutRow.orientation = .horizontal
        lockTimeoutRow.alignment = .centerY
        lockTimeoutRow.spacing = 10
        lockTimeoutNote.font = .systemFont(ofSize: 11)
        lockTimeoutNote.textColor = .secondaryLabelColor
        lockICloudNote.font = .systemFont(ofSize: 11)
        lockICloudNote.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [
            hidden, lockTimeoutRow, lockTimeoutNote, lockICloudCheck, lockICloudNote, relay, readReceiptsCheck,
            readReceiptsNote, sends, linkPreviewsCheck, linkPreviewsNote, cleanRow, cleanReceivedLinksCheck,
            cleanReceivedLinksNote, statusLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(4, after: lockTimeoutRow)
        stack.setCustomSpacing(12, after: lockTimeoutNote)
        stack.setCustomSpacing(16, after: lockICloudNote)
        stack.setCustomSpacing(16, after: readReceiptsNote)
        stack.setCustomSpacing(16, after: linkPreviewsNote)
        stack.setCustomSpacing(16, after: cleanReceivedLinksNote)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -24),
            lockTimeoutNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            lockICloudNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            readReceiptsNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            linkPreviewsNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cleanReceivedLinksNote.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        view = root
        phaseLoop = ObservationLoop { [weak self] in self?.observePhase() }
        lockSyncLoop = ObservationLoop { [weak self] in self?.refreshLockSync() }
        lockSessionToken = MacChatLockSession.shared.addStateObserver { [weak self] in self?.syncLockTimeout() }
        reloadValues()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadValues()
    }

    private var activeAccountId: Int? {
        if case .ready(let accountId) = model.phase { accountId } else { nil }
    }

    private func observePhase() {
        if activeAccountId != loadedAccountId {
            reloadValues()
        }
    }

    private var linkCleaningEnabled: Bool {
        cleanLinksCheck.state == .on || cleanReceivedLinksCheck.state == .on
    }

    private func reloadValues() {
        syncLockTimeout()
        cleanLinksCheck.state = UserDefaults.standard.bool(forKey: PastedLinkCleaner.preferenceKey) ? .on : .off
        cleanReceivedLinksCheck.state = UserDefaults.standard.bool(forKey: PastedLinkCleaner.receivedKey) ? .on : .off
        filterButton.isEnabled = linkCleaningEnabled && filterDownload == nil
        linkPreviewsCheck.state = PrivacyPreferences.linkPreviewsEnabled() ? .on : .off
        loadTask?.cancel()
        loadedReadReceipts = nil
        readReceiptsCheck.isEnabled = false
        guard let accountId = activeAccountId, let client = model.client else {
            loadedAccountId = nil
            return
        }
        loadedAccountId = accountId
        loadTask = Task { [weak self] in
            let value = await PrivacyPreferences.loadReadReceipts(client, accountId: accountId)
            guard let self, !Task.isCancelled, self.activeAccountId == accountId else { return }
            self.loadedReadReceipts = value
            if let value {
                self.readReceiptsCheck.state = value ? .on : .off
                self.readReceiptsCheck.isEnabled = true
            }
        }
    }

    @objc private func readReceiptsToggled() {
        guard let accountId = activeAccountId, let client = model.client, let previous = loadedReadReceipts else { return }
        let next = readReceiptsCheck.state == .on
        guard next != previous else { return }
        readReceiptsCheck.isEnabled = false
        readReceiptsTask?.cancel()
        readReceiptsTask = Task { [weak self] in
            guard let self else { return }
            defer { self.readReceiptsCheck.isEnabled = true }
            do {
                try await PrivacyPreferences.saveReadReceipts(next, client: client, accountId: accountId)
                guard !Task.isCancelled, self.activeAccountId == accountId else { return }
                self.loadedReadReceipts = next
                self.statusLabel.textColor = .secondaryLabelColor
                self.statusLabel.stringValue = String(localized: "Saved")
            } catch {
                guard !Task.isCancelled else { return }
                self.readReceiptsCheck.state = previous ? .on : .off
                self.statusLabel.textColor = .systemRed
                self.statusLabel.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func editFilter() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Custom filter list")
        alert.informativeText = String(localized: "Enter a $removeparam list URL, or clear it to use the built-in rules.")
        let field = NSTextField(string: TrackingFilterStore.shared.address)
        field.frame.size = NSSize(width: 360, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            filterButton.isEnabled = false
            statusLabel.stringValue = String(localized: "Downloading…")
            filterDownload = Task {
                defer {
                    filterDownload = nil
                    filterButton.isEnabled = linkCleaningEnabled
                }
                do {
                    try await TrackingFilterStore.shared.apply(field.stringValue, model: model)
                    statusLabel.stringValue = ""
                } catch { statusLabel.stringValue = error.localizedDescription }
            }
        }
    }

    @objc private func cleanLinksToggled() {
        filterButton.isEnabled = linkCleaningEnabled && filterDownload == nil
        UserDefaults.standard.set(cleanLinksCheck.state == .on, forKey: PastedLinkCleaner.preferenceKey)
    }

    @objc private func cleanReceivedLinksToggled() {
        filterButton.isEnabled = linkCleaningEnabled && filterDownload == nil
        UserDefaults.standard.set(cleanReceivedLinksCheck.state == .on, forKey: PastedLinkCleaner.receivedKey)
        PastedLinkCleaner.forgetReceived()
    }

    private func refreshLockSync() {
        guard let accountId = activeAccountId, let store = model.chatLockSync, store.accountId == accountId else {
            lockICloudCheck.isEnabled = false
            lockICloudCheck.state = .off
            lockICloudNote.stringValue = String(localized: "Create or sign in to a profile first.")
            return
        }
        lockICloudCheck.isEnabled = true
        lockICloudCheck.state = store.syncWithICloud ? .on : .off
        switch store.cloudStatus {
        case .idle:
            lockICloudNote.stringValue = String(
                localized:
                    "Keep locked chats and their notification settings in sync across your iPhone and Mac. Only hashed chat identifiers are stored in iCloud Drive."
            )
        case .syncing:
            lockICloudNote.stringValue = String(localized: "Syncing locked chats with iCloud Drive…")
        case .synced(let date):
            if date == .distantPast {
                lockICloudNote.stringValue = String(localized: "Locked chats are synced with iCloud Drive.")
            } else {
                lockICloudNote.stringValue = String(
                    localized:
                        "Locked chats are saved in iCloud Drive. Last synced \(date.formatted(date: .abbreviated, time: .shortened))."
                )
            }
        case .unavailable:
            lockICloudNote.stringValue = String(
                localized:
                    "iCloud Drive is unavailable on this device. Check that you're signed in to iCloud and iCloud Drive is turned on in Settings."
            )
        case .failed(let message):
            lockICloudNote.stringValue = String(localized: "Couldn't sync with iCloud Drive: \(message)")
        }
    }

    @objc private func lockTimeoutChanged() {
        guard let raw = lockTimeoutPopup.selectedItem?.representedObject as? String,
            let timeout = MacChatLockTimeout(rawValue: raw)
        else { return }
        MacChatLockSession.shared.timeout = timeout
    }

    private func syncLockTimeout() {
        let raw = MacChatLockSession.shared.timeout.rawValue
        if let idx = lockTimeoutPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == raw }) {
            lockTimeoutPopup.selectItem(at: idx)
        }
    }

    @objc private func lockICloudToggled() {
        guard let accountId = activeAccountId else { return }
        let store = model.ensureChatLockSync(accountId: accountId)
        store.syncWithICloud = lockICloudCheck.state == .on
        refreshLockSync()
    }

    @objc private func linkPreviewsToggled() {
        let on = linkPreviewsCheck.state == .on
        PrivacyPreferences.setLinkPreviewsEnabled(on)
        if !on { LinkPreviewStore.cancelAll() }
    }

}
