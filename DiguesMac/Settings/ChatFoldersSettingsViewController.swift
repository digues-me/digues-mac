import AppKit

/// Settings -> Chat Folders: manage folders, reorder tabs (including All Chats), add recommended presets,
/// toggle folder tags in the chat list, and opt into iCloud Drive sync.
@MainActor
final class ChatFoldersSettingsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private static let dragType = NSPasteboard.PasteboardType("dev.ondori.Digues.chatFolderTab")
    private static let rowHeight: CGFloat = 32

    private let folders: ChatFolderStore
    private let chats: ChatListStore
    private let focusTableOnAppear: Bool

    private let form = SettingsForm()
    let foldersTable = FolderListTableView()
    private let tableScroll = NSScrollView()
    private var tableHeight: NSLayoutConstraint?
    private let tableMenu = NSMenu()

    private let recommendedSection = NSStackView()
    private let recommendedRows = NSStackView()
    private lazy var showTagsToggle = SettingsToggle(
        String(localized: "Show Folder Tags"), on: folders.showFolderTags
    ) { [weak self] on in
        self?.folders.showFolderTags = on
    }
    private lazy var iCloudToggle = SettingsToggle(
        String(localized: "Sync with iCloud Drive"), on: folders.syncWithICloud
    ) { [weak self] on in
        self?.folders.syncWithICloud = on
    }
    private let iCloudNote = NSTextField(wrappingLabelWithString: "")

    private struct RowSnapshot: Equatable {
        let tab: ChatFolderTabId
        let title: String
        let color: ChatFolderColor?
    }

    private var tabs: [ChatFolderTabId] = []
    private var renderedRows: [RowSnapshot] = []
    private var renderedRecommended: [RecommendedChatFolder]?
    private var observation: ObservationLoop?

    init(folders: ChatFolderStore, chats: ChatListStore, focusTableOnAppear: Bool = false) {
        self.folders = folders
        self.chats = chats
        self.focusTableOnAppear = focusTableOnAppear
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit { observation?.cancel() }

    override func loadView() {
        form.heading(String(localized: "Folders"))

        let createButton = NSButton(
            title: String(localized: "Create a Folder"), target: self, action: #selector(createFolder))
        createButton.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        createButton.imagePosition = .imageLeading
        form.addArrangedSubview(createButton)

        configureTable()
        form.addArrangedSubview(tableScroll)
        let height = tableScroll.heightAnchor.constraint(equalToConstant: Self.rowHeight + 4)
        tableHeight = height
        NSLayoutConstraint.activate([
            tableScroll.widthAnchor.constraint(equalTo: form.widthAnchor),
            height,
        ])

        recommendedSection.orientation = .vertical
        recommendedSection.alignment = .leading
        recommendedSection.spacing = 8
        let recHeading = NSTextField(labelWithString: String(localized: "Recommended Folders"))
        recHeading.font = .preferredFont(forTextStyle: .headline)
        recommendedSection.addArrangedSubview(recHeading)
        recommendedRows.orientation = .vertical
        recommendedRows.alignment = .leading
        recommendedRows.spacing = 8
        recommendedSection.addArrangedSubview(recommendedRows)
        form.setCustomSpacing(24, after: tableScroll)
        form.addArrangedSubview(recommendedSection)
        recommendedSection.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        recommendedRows.widthAnchor.constraint(equalTo: recommendedSection.widthAnchor).isActive = true

        form.setCustomSpacing(24, after: recommendedSection)
        form.addArrangedSubview(showTagsToggle)
        form.setCustomSpacing(16, after: showTagsToggle)
        form.addArrangedSubview(iCloudToggle)

        iCloudNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iCloudNote.font = .preferredFont(forTextStyle: .subheadline)
        iCloudNote.textColor = .secondaryLabelColor
        form.setCustomSpacing(8, after: iCloudToggle)
        form.addArrangedSubview(iCloudNote)
        iCloudNote.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        view = form.page()
        observation = ObservationLoop { [weak self] in self?.refresh() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if focusTableOnAppear, let firstFolder = tabs.firstIndex(where: { if case .folder = $0 { true } else { false } }) {
            foldersTable.selectRowIndexes(IndexSet(integer: firstFolder), byExtendingSelection: false)
            view.window?.makeFirstResponder(foldersTable)
        }
    }

    private func configureTable() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        column.resizingMask = .autoresizingMask
        foldersTable.addTableColumn(column)
        foldersTable.headerView = nil
        foldersTable.style = .plain
        foldersTable.rowHeight = Self.rowHeight
        foldersTable.usesAutomaticRowHeights = false
        foldersTable.allowsMultipleSelection = false
        foldersTable.dataSource = self
        foldersTable.delegate = self
        foldersTable.target = self
        foldersTable.doubleAction = #selector(editSelectedFolder)
        foldersTable.registerForDraggedTypes([Self.dragType])
        foldersTable.setDraggingSourceOperationMask(.move, forLocal: true)
        foldersTable.onDelete = { [weak self] in self?.deleteSelectedFolder() }
        foldersTable.onReturn = { [weak self] in self?.editSelectedFolder() }

        tableMenu.delegate = self
        foldersTable.menu = tableMenu

        tableScroll.documentView = foldersTable
        tableScroll.hasVerticalScroller = false
        tableScroll.hasHorizontalScroller = false
        tableScroll.drawsBackground = false
        tableScroll.borderType = .bezelBorder
    }

    private func refresh() {
        let ordered = folders.orderedTabs
        let snapshot = ordered.map { tab -> RowSnapshot in
            switch tab {
            case .allChats:
                return RowSnapshot(tab: tab, title: String(localized: "All Chats"), color: nil)
            case .folder(let id):
                let folder = folders.folder(id: id)
                return RowSnapshot(tab: tab, title: folder?.title ?? "", color: folder?.color)
            }
        }
        if snapshot != renderedRows {
            let selectedTab =
                foldersTable.selectedRow >= 0 && tabs.indices.contains(foldersTable.selectedRow)
                ? tabs[foldersTable.selectedRow] : nil
            tabs = ordered
            renderedRows = snapshot
            foldersTable.reloadData()
            if let selectedTab, let index = tabs.firstIndex(of: selectedTab) {
                foldersTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
            let rowStep = Self.rowHeight + foldersTable.intercellSpacing.height
            tableHeight?.constant = max(Self.rowHeight, CGFloat(tabs.count) * rowStep) + 4
        }

        let presets = folders.availableRecommended
        if presets != renderedRecommended {
            renderedRecommended = presets
            rebuildRecommended(presets)
        }
        showTagsToggle.state = folders.showFolderTags ? .on : .off
        iCloudToggle.state = folders.syncWithICloud ? .on : .off
        iCloudNote.stringValue = iCloudFooterText
    }

    private func rebuildRecommended(_ presets: [RecommendedChatFolder]) {
        recommendedSection.isHidden = presets.isEmpty
        for view in recommendedRows.arrangedSubviews {
            recommendedRows.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for preset in presets {
            let title = NSTextField(labelWithString: preset.title)
            title.font = .preferredFont(forTextStyle: .body)
            let subtitle = NSTextField(labelWithString: preset.subtitle)
            subtitle.font = .preferredFont(forTextStyle: .subheadline)
            subtitle.textColor = .secondaryLabelColor
            let textStack = NSStackView(views: [title, subtitle])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2

            let addButton = PresetAddButton(preset: preset) { [weak self] preset in
                self?.folders.addRecommended(preset)
            }
            let row = NSStackView(views: [textStack, NSView(), addButton])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            recommendedRows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: recommendedRows.widthAnchor).isActive = true
        }
    }

    private var iCloudFooterText: String {
        switch folders.cloudStatus {
        case .off:
            String(localized: "Keeps folders the same on your devices")
        case .syncing:
            String(localized: "Syncing folders with iCloud Drive…")
        case .synced(let date):
            if date == .distantPast {
                String(localized: "Folders are synced with iCloud Drive.")
            } else {
                String(
                    localized:
                        "Folders are saved in iCloud Drive. Last synced \(date.formatted(date: .abbreviated, time: .shortened))."
                )
            }
        case .unavailable:
            String(
                localized:
                    "iCloud Drive is unavailable on this device. Check that you're signed in to iCloud and iCloud Drive is turned on in Settings."
            )
        case .failed(let message):
            String(localized: "Couldn't sync with iCloud Drive: \(message)")
        }
    }

    // MARK: Actions

    @objc private func createFolder() {
        presentEditor(editing: nil)
    }

    @objc private func editSelectedFolder() {
        let row = foldersTable.clickedRow >= 0 ? foldersTable.clickedRow : foldersTable.selectedRow
        guard tabs.indices.contains(row), case .folder(let id) = tabs[row], let folder = folders.folder(id: id) else { return }
        presentEditor(editing: folder)
    }

    private func deleteSelectedFolder() {
        let row = foldersTable.selectedRow
        guard tabs.indices.contains(row), case .folder(let id) = tabs[row] else { return }
        folders.delete(id)
    }

    private func presentEditor(editing: ChatFolder?) {
        let sheet = ChatFolderEditorSheetController(folders: folders, chats: chats, editing: editing)
        presentAsSheet(sheet)
    }

    // MARK: NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        tabs.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard tabs.indices.contains(row) else { return nil }
        let cell =
            tableView.makeView(withIdentifier: FolderSettingsRowView.identifier, owner: nil) as? FolderSettingsRowView
            ?? FolderSettingsRowView()
        switch tabs[row] {
        case .allChats:
            cell.configure(title: String(localized: "All Chats"), color: nil, isFolder: false)
        case .folder(let id):
            let folder = folders.folder(id: id)
            cell.configure(title: folder?.title ?? "", color: folder?.color, isFolder: true)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard tabs.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.dragType)
        return item
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard dropOperation == .above, info.draggingPasteboard.string(forType: Self.dragType) != nil else { return [] }
        return .move
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let raw = info.draggingPasteboard.string(forType: Self.dragType), let source = Int(raw),
            tabs.indices.contains(source)
        else { return false }
        folders.moveTabs(fromOffsets: IndexSet(integer: source), toOffset: row)
        return true
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let row = foldersTable.clickedRow >= 0 ? foldersTable.clickedRow : foldersTable.selectedRow
        guard tabs.indices.contains(row) else { return }
        let tab = tabs[row]

        if case .folder = tab {
            let edit = NSMenuItem(
                title: String(localized: "Edit Folder"), action: #selector(contextEdit(_:)), keyEquivalent: "")
            edit.target = self
            edit.tag = row
            edit.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            menu.addItem(edit)
            menu.addItem(.separator())
        }

        let up = NSMenuItem(title: String(localized: "Move Up"), action: #selector(contextMoveUp(_:)), keyEquivalent: "")
        up.target = self
        up.tag = row
        up.isEnabled = row > 0
        menu.addItem(up)

        let down = NSMenuItem(title: String(localized: "Move Down"), action: #selector(contextMoveDown(_:)), keyEquivalent: "")
        down.target = self
        down.tag = row
        down.isEnabled = row < tabs.count - 1
        menu.addItem(down)

        menu.addItem(.separator())
        let delete = NSMenuItem(
            title: String(localized: "Delete Folder"), action: #selector(contextDelete(_:)), keyEquivalent: "")
        delete.target = self
        delete.tag = row
        delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        if case .folder = tab { delete.isEnabled = true } else { delete.isEnabled = false }
        menu.addItem(delete)
    }

    @objc private func contextEdit(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag), case .folder(let id) = tabs[sender.tag],
            let folder = folders.folder(id: id)
        else { return }
        presentEditor(editing: folder)
    }

    @objc private func contextMoveUp(_ sender: NSMenuItem) {
        let row = sender.tag
        guard row > 0, tabs.indices.contains(row) else { return }
        folders.moveTabs(fromOffsets: IndexSet(integer: row), toOffset: row - 1)
    }

    @objc private func contextMoveDown(_ sender: NSMenuItem) {
        let row = sender.tag
        guard row + 1 < tabs.count else { return }
        folders.moveTabs(fromOffsets: IndexSet(integer: row), toOffset: row + 2)
    }

    @objc private func contextDelete(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag), case .folder(let id) = tabs[sender.tag] else { return }
        folders.delete(id)
    }
}

@MainActor
final class FolderListTableView: NSTableView {
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117:  // Backspace / Forward Delete
            onDelete?()
        case 36, 76:  // Return / Enter
            onReturn?()
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
private final class FolderSettingsRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("FolderSettingsRow")

    private let titleLabel = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let chevron = NSImageView()
    private var folderColor: ChatFolderColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        titleLabel.lineBreakMode = .byTruncatingTail
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 7
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor

        for view in [titleLabel, dot, chevron] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: dot.leadingAnchor, constant: -8),

            dot.widthAnchor.constraint(equalToConstant: 14),
            dot.heightAnchor.constraint(equalToConstant: 14),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -8),

            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(title: String, color: ChatFolderColor?, isFolder: Bool) {
        titleLabel.stringValue = title
        folderColor = color
        dot.isHidden = color == nil
        chevron.isHidden = !isFolder
        updateDotColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDotColor()
    }

    private func updateDotColor() {
        guard let folderColor else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            dot.layer?.backgroundColor = NSColor(folderColor.color(isDark: dark)).cgColor
        }
    }
}

@MainActor
private final class PresetAddButton: NSButton {
    private let preset: RecommendedChatFolder
    private let onAdd: (RecommendedChatFolder) -> Void

    init(preset: RecommendedChatFolder, onAdd: @escaping (RecommendedChatFolder) -> Void) {
        self.preset = preset
        self.onAdd = onAdd
        super.init(frame: .zero)
        title = String(localized: "Add")
        bezelStyle = .push
        controlSize = .regular
        target = self
        action = #selector(tapped)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func tapped() { onAdd(preset) }
}
