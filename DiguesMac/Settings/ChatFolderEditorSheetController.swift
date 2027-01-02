import AppKit
import Chatmail

enum ChatFolderPickerMode {
    case include
    case exclude
}

/// Sheet for creating or editing a chat folder: name, included/excluded chats & types, and tag color.
@MainActor
final class ChatFolderEditorSheetController: NSViewController, NSTextFieldDelegate {
    private let folders: ChatFolderStore
    private let chats: ChatListStore
    private let editing: ChatFolder?

    private(set) var draft: ChatFolder
    private var expandedIncluded = false
    private var expandedExcluded = false

    private let scroll = OverlayScrollView()
    private let form = SettingsForm()
    let nameField = NSTextField()
    private let includedList = NSStackView()
    private let excludedList = NSStackView()
    private let colorHeaderPreview = FolderColorPreviewView()
    private var swatches: [FolderColorSwatchButton] = []
    private let customColorCheck = NSImageView()
    private let customColorWell = NSColorWell()
    private var updatingColorWell = false
    private let hideFromAllSwitch = NSSwitch()
    let saveButton = NSButton()
    private let cancelButton = NSButton()

    init(folders: ChatFolderStore, chats: ChatListStore, editing: ChatFolder?) {
        self.folders = folders
        self.chats = chats
        self.editing = editing
        self.draft = editing ?? ChatFolder(title: "")
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    private var allChats: [ChatListItem] { chats.allChatsIncludingArchived }

    private var includedChats: [ChatListItem] {
        allChats.filter { chat in
            draft.includedChatIds.contains(chat.id) || draft.includedChatKeys.contains(chat.folderSyncKey)
        }
    }

    private var excludedChats: [ChatListItem] {
        allChats.filter { chat in
            draft.excludedChatIds.contains(chat.id) || draft.excludedChatKeys.contains(chat.folderSyncKey)
        }
    }

    /// Toggles a chat in the include or exclude list, matching iOS (`excluding` also clears any explicit include).
    static func toggleChat(_ chat: ChatListItem, mode: ChatFolderPickerMode, in draft: inout ChatFolder) {
        let key = chat.folderSyncKey
        switch mode {
        case .include:
            if isChatSelected(chat, mode: .include, in: draft) {
                draft.includedChatIds.removeAll { $0 == chat.id }
                draft.includedChatKeys.removeAll { $0 == key }
            } else {
                draft.include(chat)
            }
        case .exclude:
            if isChatSelected(chat, mode: .exclude, in: draft) {
                draft.excludedChatIds.removeAll { $0 == chat.id }
                draft.excludedChatKeys.removeAll { $0 == key }
            } else {
                draft.includedChatIds.removeAll { $0 == chat.id }
                draft.includedChatKeys.removeAll { $0 == key }
                if !draft.excludedChatIds.contains(chat.id) { draft.excludedChatIds.append(chat.id) }
                if !draft.excludedChatKeys.contains(key) { draft.excludedChatKeys.append(key) }
            }
        }
    }

    static func isChatSelected(_ chat: ChatListItem, mode: ChatFolderPickerMode, in draft: ChatFolder) -> Bool {
        switch mode {
        case .include:
            draft.includedChatIds.contains(chat.id) || draft.includedChatKeys.contains(chat.folderSyncKey)
        case .exclude:
            draft.excludedChatIds.contains(chat.id) || draft.excludedChatKeys.contains(chat.folderSyncKey)
        }
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 560))

        let titleLabel = NSTextField(
            labelWithString: editing == nil ? String(localized: "New Folder") : String(localized: "Edit Folder"))
        titleLabel.font = MacTypography.header
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        buildForm()
        doc.addSubview(form)
        scroll.documentView = doc

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.title = String(localized: "Cancel")
        cancelButton.bezelStyle = .push
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)

        saveButton.title = String(localized: "Save")
        saveButton.bezelStyle = .push
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveTapped)

        let footer = NSStackView(views: [NSView(), cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        for subview in [titleLabel, scroll, separator, footer] as [NSView] {
            root.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            scroll.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor),

            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            form.topAnchor.constraint(equalTo: doc.topAnchor, constant: 8),
            form.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
            form.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
            form.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),

            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])

        view = root
        refresh()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        customColorWell.deactivate()
    }

    private func buildForm() {
        form.heading(String(localized: "Folder Name"))
        nameField.stringValue = draft.title
        nameField.delegate = self
        form.addArrangedSubview(nameField)
        nameField.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        form.heading(String(localized: "Included Chats"))
        includedList.orientation = .vertical
        includedList.alignment = .leading
        includedList.spacing = 6
        form.addArrangedSubview(includedList)
        includedList.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let addIncluded = NSButton(
            title: String(localized: "Add Chats"), target: self, action: #selector(openIncludePicker))
        addIncluded.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addIncluded.imagePosition = .imageLeading
        form.addArrangedSubview(addIncluded)
        form.note(String(localized: "Choose chats or types of chats that will appear in this folder."))

        form.heading(String(localized: "Excluded Chats"))
        excludedList.orientation = .vertical
        excludedList.alignment = .leading
        excludedList.spacing = 6
        form.addArrangedSubview(excludedList)
        excludedList.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let addExcluded = NSButton(
            title: String(localized: "Add Chats to Exclude"), target: self, action: #selector(openExcludePicker))
        addExcluded.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addExcluded.imagePosition = .imageLeading
        form.addArrangedSubview(addExcluded)
        form.note(String(localized: "Choose chats or types of chats that will not appear in this folder."))

        // Color header with live tag preview
        let colorTitle = NSTextField(labelWithString: String(localized: "Folder Color"))
        colorTitle.font = .preferredFont(forTextStyle: .headline)
        let colorHeader = NSStackView(views: [colorTitle, colorHeaderPreview, NSView()])
        colorHeader.orientation = .horizontal
        colorHeader.alignment = .centerY
        colorHeader.spacing = 8
        if let last = form.arrangedSubviews.last { form.setCustomSpacing(24, after: last) }
        form.addArrangedSubview(colorHeader)
        colorHeader.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let swatchItems: [ChatFolderColor?] = ChatFolderColor.presets.map { Optional($0) } + [nil]
        let swatchGrid = NSStackView()
        swatchGrid.orientation = .vertical
        swatchGrid.alignment = .leading
        swatchGrid.spacing = 6
        for rowStart in stride(from: 0, to: swatchItems.count, by: 8) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.distribution = .equalSpacing
            for item in swatchItems[rowStart..<min(rowStart + 8, swatchItems.count)] {
                let swatch = FolderColorSwatchButton(color: item) { [weak self] chosen in
                    self?.selectColor(chosen)
                }
                swatches.append(swatch)
                row.addArrangedSubview(swatch)
            }
            swatchGrid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: swatchGrid.widthAnchor).isActive = true
        }
        form.addArrangedSubview(swatchGrid)
        swatchGrid.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let customLabel = NSTextField(labelWithString: String(localized: "Custom Color"))
        customLabel.font = .preferredFont(forTextStyle: .body)
        customColorCheck.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        customColorCheck.setAccessibilityElement(false)
        customColorCheck.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        customColorCheck.contentTintColor = .controlAccentColor
        customColorCheck.isHidden = true
        customColorWell.supportsAlpha = false
        customColorWell.target = self
        customColorWell.action = #selector(customColorChanged(_:))
        customColorWell.setAccessibilityLabel(String(localized: "Custom Color"))
        customColorWell.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            customColorWell.widthAnchor.constraint(equalToConstant: 44),
            customColorWell.heightAnchor.constraint(equalToConstant: 24),
        ])
        let customRow = NSStackView(views: [customLabel, NSView(), customColorCheck, customColorWell])
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 8
        form.setCustomSpacing(12, after: swatchGrid)
        form.addArrangedSubview(customRow)
        customRow.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let hideLabel = NSTextField(labelWithString: String(localized: "Hide from All"))
        hideLabel.font = .preferredFont(forTextStyle: .body)
        hideFromAllSwitch.target = self
        hideFromAllSwitch.action = #selector(hideFromAllToggled(_:))
        hideFromAllSwitch.setAccessibilityLabel(String(localized: "Hide from All"))
        let hideRow = NSStackView(views: [hideLabel, NSView(), hideFromAllSwitch])
        hideRow.orientation = .horizontal
        hideRow.alignment = .centerY
        hideRow.spacing = 8
        form.setCustomSpacing(20, after: customRow)
        form.addArrangedSubview(hideRow)
        hideRow.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        form.note(String(localized: "Chats in this folder will not appear in All Chats."))

        if editing != nil {
            let deleteButton = NSButton(
                title: String(localized: "Delete Folder"), target: self, action: #selector(deleteFolder))
            deleteButton.bezelStyle = .push
            deleteButton.hasDestructiveAction = true
            if let last = form.arrangedSubviews.last { form.setCustomSpacing(24, after: last) }
            form.addArrangedSubview(deleteButton)
        }
    }

    @objc private func hideFromAllToggled(_ sender: NSSwitch) {
        draft.hideFromAllChats = sender.state == .on
    }

    private func selectColor(_ color: ChatFolderColor?) {
        draft.color = color
        refreshColorSection()
    }

    @objc private func customColorChanged(_ sender: NSColorWell) {
        guard !updatingColorWell,
            let srgb = sender.color.usingColorSpace(.sRGB)
        else { return }
        let r = UInt32(max(0, min(255, round(srgb.redComponent * 255))))
        let g = UInt32(max(0, min(255, round(srgb.greenComponent * 255))))
        let b = UInt32(max(0, min(255, round(srgb.blueComponent * 255))))
        draft.color = .custom((r << 16) | (g << 8) | b)
        refreshColorSection()
    }

    func refresh() {
        rebuildIncluded()
        rebuildExcluded()
        refreshColorSection()
        hideFromAllSwitch.state = draft.hideFromAllChats ? .on : .off
        saveButton.isEnabled = draft.isValid
    }

    private func refreshColorSection() {
        for swatch in swatches {
            swatch.isSelectedSwatch = swatch.color == draft.color
        }
        let isCustom = draft.color?.isCustom == true
        customColorCheck.isHidden = !isCustom
        updatingColorWell = true
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let rawHex = draft.color?.customRGBHex {
            customColorWell.color = NSColor(
                srgbRed: CGFloat((rawHex >> 16) & 0xFF) / 255,
                green: CGFloat((rawHex >> 8) & 0xFF) / 255,
                blue: CGFloat(rawHex & 0xFF) / 255,
                alpha: 1
            )
        } else if let color = draft.color {
            customColorWell.color = NSColor(color.color(isDark: dark))
        } else {
            customColorWell.color = .controlAccentColor
        }
        updatingColorWell = false
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        colorHeaderPreview.configure(title: trimmed.isEmpty ? String(localized: "Tag") : trimmed, color: draft.color)
    }

    private func rebuildIncluded() {
        for view in includedList.arrangedSubviews {
            includedList.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let categories = ChatFolderIncludeCategory.allCases.filter { draft.includeCategories.contains($0) }
        let chats = includedChats
        let total = categories.count + chats.count
        let limit = expandedIncluded ? total : 5
        let visibleCategories = Array(categories.prefix(limit))
        let remainingForChats = max(0, limit - visibleCategories.count)
        let visibleChats = Array(chats.prefix(remainingForChats))
        let hiddenCount = max(0, total - visibleCategories.count - visibleChats.count)

        for category in visibleCategories {
            let row = makeCategoryRow(title: category.title, symbol: category.systemImage, hex: category.badgeHex) {
                [weak self] in
                self?.draft.includeCategories.remove(category)
                self?.refresh()
            }
            includedList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: includedList.widthAnchor).isActive = true
        }
        for chat in visibleChats {
            let row = makeChatRow(chat: chat) { [weak self] in
                self?.draft.includedChatIds.removeAll { $0 == chat.id }
                self?.draft.includedChatKeys.removeAll { $0 == chat.folderSyncKey }
                self?.refresh()
            }
            includedList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: includedList.widthAnchor).isActive = true
        }
        if hiddenCount > 0 {
            let more = ActionButton(title: String(localized: "Show \(hiddenCount) More Chats")) { [weak self] in
                self?.expandedIncluded = true
                self?.refresh()
            }
            more.bezelStyle = .inline
            includedList.addArrangedSubview(more)
        }
        includedList.isHidden = total == 0
    }

    private func rebuildExcluded() {
        for view in excludedList.arrangedSubviews {
            excludedList.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let categories = ChatFolderExcludeCategory.allCases.filter { draft.excludeCategories.contains($0) }
        let chats = excludedChats
        let total = categories.count + chats.count
        let limit = expandedExcluded ? total : 5
        let visibleCategories = Array(categories.prefix(limit))
        let remainingForChats = max(0, limit - visibleCategories.count)
        let visibleChats = Array(chats.prefix(remainingForChats))
        let hiddenCount = max(0, total - visibleCategories.count - visibleChats.count)

        for category in visibleCategories {
            let row = makeCategoryRow(title: category.title, symbol: category.systemImage, hex: category.badgeHex) {
                [weak self] in
                self?.draft.excludeCategories.remove(category)
                self?.refresh()
            }
            excludedList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: excludedList.widthAnchor).isActive = true
        }
        for chat in visibleChats {
            let row = makeChatRow(chat: chat) { [weak self] in
                self?.draft.excludedChatIds.removeAll { $0 == chat.id }
                self?.draft.excludedChatKeys.removeAll { $0 == chat.folderSyncKey }
                self?.refresh()
            }
            excludedList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: excludedList.widthAnchor).isActive = true
        }
        if hiddenCount > 0 {
            let more = ActionButton(title: String(localized: "Show \(hiddenCount) More Chats")) { [weak self] in
                self?.expandedExcluded = true
                self?.refresh()
            }
            more.bezelStyle = .inline
            excludedList.addArrangedSubview(more)
        }
        excludedList.isHidden = total == 0
    }

    private func makeCategoryRow(title: String, symbol: String, hex: UInt32, onRemove: @escaping () -> Void) -> NSView {
        let badge = CategoryIconBadge(symbol: symbol, hex: hex)
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        let remove = ActionButton(title: String(localized: "Remove"), onPress: onRemove)
        remove.controlSize = .small
        remove.bezelStyle = .push
        let row = NSStackView(views: [badge, label, NSView(), remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func makeChatRow(chat: ChatListItem, onRemove: @escaping () -> Void) -> NSView {
        let avatar = AvatarView()
        avatar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 24),
            avatar.heightAnchor.constraint(equalToConstant: 24),
        ])
        avatar.show(chat)
        let label = NSTextField(labelWithString: chat.name)
        label.lineBreakMode = .byTruncatingTail
        let remove = ActionButton(title: String(localized: "Remove"), onPress: onRemove)
        remove.controlSize = .small
        remove.bezelStyle = .push
        let row = NSStackView(views: [avatar, label, NSView(), remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as AnyObject? === nameField else { return }
        draft.title = nameField.stringValue
        saveButton.isEnabled = draft.isValid
        refreshColorSection()
    }

    // MARK: Actions

    @objc private func openIncludePicker() {
        presentPicker(mode: .include)
    }

    @objc private func openExcludePicker() {
        presentPicker(mode: .exclude)
    }

    private func presentPicker(mode: ChatFolderPickerMode) {
        let picker = ChatFolderChatPickerController(
            mode: mode,
            allChats: allChats,
            readDraft: { [weak self] in self?.draft ?? ChatFolder(title: "") },
            mutateDraft: { [weak self] edit in
                guard let self else { return }
                edit(&self.draft)
                self.refresh()
            }
        )
        presentAsSheet(picker)
    }

    @objc private func deleteFolder() {
        guard let editing else { return }
        folders.delete(editing.id)
        dismiss(nil)
    }

    @objc private func cancelTapped() {
        dismiss(nil)
    }

    @objc func saveTapped() {
        var cleaned = draft
        cleaned.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.isValid else { return }
        if editing != nil {
            folders.update(cleaned)
        } else {
            folders.create(cleaned)
        }
        dismiss(nil)
    }
}

// MARK: - Chat & Category Picker Sheet

@MainActor
private final class ChatFolderChatPickerController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSSearchFieldDelegate
{
    private enum Row {
        case section(String)
        case includeCategory(ChatFolderIncludeCategory)
        case excludeCategory(ChatFolderExcludeCategory)
        case chat(ChatListItem)
    }

    private let mode: ChatFolderPickerMode
    private let allChats: [ChatListItem]
    private let readDraft: () -> ChatFolder
    private let mutateDraft: ((inout ChatFolder) -> Void) -> Void

    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private let scrollView = OverlayScrollView()
    private var rows: [Row] = []
    private var query = ""

    init(
        mode: ChatFolderPickerMode,
        allChats: [ChatListItem],
        readDraft: @escaping () -> ChatFolder,
        mutateDraft: @escaping ((inout ChatFolder) -> Void) -> Void
    ) {
        self.mode = mode
        self.allChats = allChats
        self.readDraft = readDraft
        self.mutateDraft = mutateDraft
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 520))

        let title = NSTextField(
            labelWithString: mode == .include ? String(localized: "Included Chats") : String(localized: "Excluded Chats"))
        title.font = MacTypography.header
        title.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = String(localized: "Search")
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("picker"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(doneTapped))
        done.bezelStyle = .push
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false

        for subview in [title, searchField, scrollView, separator, done] as [NSView] {
            root.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            title.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            searchField.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: separator.topAnchor),

            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -10),

            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])

        view = root
        rebuildRows()
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss(nil)
    }

    @objc private func doneTapped() {
        dismiss(nil)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as AnyObject? === searchField else { return }
        query = searchField.stringValue
        rebuildRows()
    }

    private func rebuildRows() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var next: [Row] = []
        if trimmed.isEmpty {
            next.append(.section(String(localized: "Chat Types")))
            switch mode {
            case .include:
                next.append(contentsOf: ChatFolderIncludeCategory.allCases.map(Row.includeCategory))
            case .exclude:
                next.append(contentsOf: ChatFolderExcludeCategory.allCases.map(Row.excludeCategory))
            }
        }
        let filtered =
            trimmed.isEmpty
            ? allChats
            : allChats.filter { $0.name.localizedStandardContains(trimmed) }
        next.append(.section(String(localized: "Chats")))
        next.append(contentsOf: filtered.map(Row.chat))
        rows = next
        tableView.reloadData()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        let isSelected: Bool
        switch rows[row] {
        case .section:
            return
        case .includeCategory(let category):
            mutateDraft { draft in
                if draft.includeCategories.contains(category) {
                    draft.includeCategories.remove(category)
                } else {
                    draft.includeCategories.insert(category)
                }
            }
            isSelected = readDraft().includeCategories.contains(category)
        case .excludeCategory(let category):
            mutateDraft { draft in
                if draft.excludeCategories.contains(category) {
                    draft.excludeCategories.remove(category)
                } else {
                    draft.excludeCategories.insert(category)
                }
            }
            isSelected = readDraft().excludeCategories.contains(category)
        case .chat(let chat):
            mutateDraft { draft in
                ChatFolderEditorSheetController.toggleChat(chat, mode: mode, in: &draft)
            }
            isSelected = ChatFolderEditorSheetController.isChatSelected(chat, mode: mode, in: readDraft())
        }
        if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? PickerRowCell {
            cell.setSelected(isSelected)
        }
    }

    // MARK: NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        if case .section = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 36 }
        switch rows[row] {
        case .section: return 24
        case .includeCategory, .excludeCategory: return 36
        case .chat: return 44
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let draft = readDraft()
        switch rows[row] {
        case .section(let title):
            let label = NSTextField(labelWithString: title)
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabelColor
            let cell = NSTableCellView()
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 20),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        case .includeCategory(let category):
            let cell =
                tableView.makeView(withIdentifier: PickerRowCell.identifier, owner: nil) as? PickerRowCell
                ?? PickerRowCell()
            cell.configureCategory(
                title: category.title, symbol: category.systemImage, hex: category.badgeHex,
                selected: draft.includeCategories.contains(category))
            return cell
        case .excludeCategory(let category):
            let cell =
                tableView.makeView(withIdentifier: PickerRowCell.identifier, owner: nil) as? PickerRowCell
                ?? PickerRowCell()
            cell.configureCategory(
                title: category.title, symbol: category.systemImage, hex: category.badgeHex,
                selected: draft.excludeCategories.contains(category))
            return cell
        case .chat(let chat):
            let cell =
                tableView.makeView(withIdentifier: PickerRowCell.identifier, owner: nil) as? PickerRowCell
                ?? PickerRowCell()
            cell.configureChat(
                chat, selected: ChatFolderEditorSheetController.isChatSelected(chat, mode: mode, in: draft))
            return cell
        }
    }
}

// MARK: - Helper Views

@MainActor
private final class CategoryIconBadge: NSView {
    private let icon = NSImageView()
    private let hex: UInt32

    init(symbol: String, hex: UInt32) {
        self.hex = hex
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        layer?.backgroundColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1).cgColor
    }
}

@MainActor
private final class FolderColorPreviewView: NSView {
    private let pill = NSTextField(labelWithString: "")
    private var folderColor: ChatFolderColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    func configure(title: String, color: ChatFolderColor?) {
        folderColor = color
        if color != nil {
            pill.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
            pill.stringValue = title.uppercased()
        } else {
            pill.font = .preferredFont(forTextStyle: .subheadline)
            pill.stringValue = String(localized: "No Tag")
        }
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if let folderColor {
                pill.textColor = NSColor(folderColor.color(isDark: dark))
                layer?.backgroundColor = NSColor(folderColor.tagBackground(isDark: dark)).cgColor
            } else {
                pill.textColor = .secondaryLabelColor
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class FolderColorSwatchButton: NSButton {
    let color: ChatFolderColor?
    private let onSelect: (ChatFolderColor?) -> Void
    var isSelectedSwatch = false {
        didSet {
            setAccessibilityValue(isSelectedSwatch ? 1 : 0)
            needsDisplay = true
        }
    }

    init(color: ChatFolderColor?, onSelect: @escaping (ChatFolderColor?) -> Void) {
        self.color = color
        self.onSelect = onSelect
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(tapped)
        setAccessibilityLabel(color?.accessibilityName ?? String(localized: "No Tag"))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func tapped() { onSelect(color) }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ringColor: NSColor
        let fillColor: NSColor
        if let color {
            let resolved = NSColor(color.color(isDark: dark))
            ringColor = resolved
            fillColor = resolved
        } else {
            ringColor = .secondaryLabelColor
            fillColor = NSColor.secondaryLabelColor.withAlphaComponent(0.25)
        }
        if isSelectedSwatch {
            let ringRect = bounds.insetBy(dx: 1.5, dy: 1.5)
            let ring = NSBezierPath(ovalIn: ringRect)
            ring.lineWidth = 2
            ringColor.setStroke()
            ring.stroke()
        }
        let inset: CGFloat = isSelectedSwatch ? 5 : 2
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
        fillColor.setFill()
        circle.fill()

        if color == nil,
            let xmark = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .bold))
        {
            let size = xmark.size
            let drawRect = CGRect(
                x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                width: size.width, height: size.height)
            NSColor.labelColor.withAlphaComponent(0.85).set()
            xmark.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        }
    }
}

@MainActor
private final class PickerRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("PickerRowCell")

    private let leadingStack = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let check = SelectionCircleView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        leadingStack.orientation = .horizontal
        leadingStack.alignment = .centerY
        leadingStack.spacing = 10
        leadingStack.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        check.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leadingStack)
        addSubview(check)
        NSLayoutConstraint.activate([
            leadingStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            leadingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            leadingStack.trailingAnchor.constraint(lessThanOrEqualTo: check.leadingAnchor, constant: -10),
            check.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            check.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setSelected(_ selected: Bool) {
        check.isSelected = selected
    }

    func configureCategory(title: String, symbol: String, hex: UInt32, selected: Bool) {
        let badge = CategoryIconBadge(symbol: symbol, hex: hex)
        titleLabel.stringValue = title
        leadingStack.setViews([badge, titleLabel], in: .leading)
        check.isSelected = selected
    }

    func configureChat(_ chat: ChatListItem, selected: Bool) {
        let avatar = AvatarView()
        avatar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 28),
            avatar.heightAnchor.constraint(equalToConstant: 28),
        ])
        avatar.show(chat)
        titleLabel.stringValue = chat.name
        leadingStack.setViews([avatar, titleLabel], in: .leading)
        check.isSelected = selected
    }
}

@MainActor
private final class SelectionCircleView: NSView {
    var isSelected = false { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 20, height: 20) }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        if isSelected {
            NSColor.controlAccentColor.setFill()
            circle.fill()
            if let image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
            {
                let size = image.size
                let rect = CGRect(
                    x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                    width: size.width, height: size.height)
                NSColor.white.set()
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            }
        } else {
            NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
            circle.lineWidth = 1.5
            circle.stroke()
        }
    }
}

@MainActor
private final class ActionButton: NSButton {
    private let onPress: () -> Void

    init(title: String, onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        self.title = title
        target = self
        action = #selector(tapped)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func tapped() { onPress() }
}
