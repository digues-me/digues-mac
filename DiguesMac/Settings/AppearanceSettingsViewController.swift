import AppKit
import UniformTypeIdentifiers

@MainActor
final class AppearanceSettingsViewController: NSViewController {
    private let store = AppearanceStore.shared
    private let power = PowerSaving.shared
    private let grid = NSGridView()
    private let modes = NSSegmentedControl()
    private let icons = NSPopUpButton()
    private let accent = NSPopUpButton()
    private let wallpaper = NSPopUpButton()
    private let blur = NSButton(checkboxWithTitle: String(localized: "Blur"), target: nil, action: nil)
    private let dim = NSButton(checkboxWithTitle: String(localized: "Dim"), target: nil, action: nil)
    private let size = NSSlider()
    private let radius = NSSlider()
    private let sizeValue = NSTextField(labelWithString: "")
    private let radiusValue = NSTextField(labelWithString: "")
    private let emoji = NSButton(checkboxWithTitle: String(localized: "Large Emoji"), target: nil, action: nil)
    private let edges = NSButton(
        checkboxWithTitle: String(localized: "Click edges to browse photos and videos"), target: nil, action: nil)
    private var features: [(PowerFeature, NSButton)] = []
    private var loop: ObservationLoop?
    private var importing: Task<Void, Never>?

    override func loadView() {
        preferredContentSize = NSSize(width: 580, height: 460)
        let root = AppearanceSettingsView(frame: CGRect(origin: .zero, size: preferredContentSize))
        root.changed = { [weak self] in if self?.isViewLoaded == true { self?.sync() } }
        grid.columnSpacing = 16
        grid.rowSpacing = 8
        grid.yPlacement = .center
        grid.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(grid)
        modes.segmentCount = NewDesignMode.allCases.count
        modes.trackingMode = .selectOne
        for (index, mode) in NewDesignMode.allCases.enumerated() {
            modes.setLabel(mode.localizedName, forSegment: index)
        }
        modes.target = self
        modes.action = #selector(pickMode)
        addRow(String(localized: "Theme"), modes)
        for icon in AppIconChoice.allCases {
            icons.addItem(withTitle: String(localized: icon.title))
            let image = MacAppIcon.image(for: icon) ?? NSImage(named: NSImage.applicationIconName)?.copy() as? NSImage
            image?.size = NSSize(width: 16, height: 16)
            icons.lastItem?.image = image
        }
        addPopup(icons, #selector(pickIcon))
        addRow(String(localized: "App Icon"), icons)
        accent.addItem(withTitle: String(localized: "Default"))
        accent.target = self
        accent.action = #selector(pickAccent)
        addRow(String(localized: "Accent Color"), accent)
        addPopup(wallpaper, #selector(pickWallpaper))
        for check in [blur, dim] { check.target = self; check.action = #selector(photoOptions) }
        addRow(String(localized: "Chat Background"), horizontal([wallpaper, blur, dim]))
        setUp(size, min: 10, max: 28, action: #selector(setTextSize))
        setUp(radius, min: 8, max: 16, action: #selector(setRadius))
        addRow(String(localized: "Message Text Size"), horizontal([size, sizeValue])).topPadding = 8
        addRow(String(localized: "Bubble Corner Radius"), horizontal([radius, radiusValue]))
        for field in [sizeValue, radiusValue] {
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        }
        emoji.target = self
        emoji.action = #selector(setEmoji)
        edges.target = self
        edges.action = #selector(setEdges)
        let media = NSStackView()
        media.orientation = .vertical
        media.alignment = .leading
        media.spacing = 4
        media.addArrangedSubview(emoji)
        let switches: [(PowerFeature, String)] = [
            (.autoplayGifs, String(localized: "Autoplay GIFs")),
            (.autoplayVideos, String(localized: "Autoplay Videos")),
            (.stickerAnimations, String(localized: "Sticker Animations")),
            (.preloadMedia, String(localized: "Preload link previews")),
        ]
        for (feature, title) in switches {
            let check = NSButton(checkboxWithTitle: title, target: self, action: #selector(setPower(_:)))
            features.append((feature, check))
            media.addArrangedSubview(check)
        }
        media.addArrangedSubview(edges)
        let mediaRow = addRow(String(localized: "Media"), media)
        mediaRow.topPadding = 8
        mediaRow.yPlacement = .top
        addRow(
            String(localized: "Tab Bar"),
            SettingsToggle(String(localized: "Contacts Tab"), on: SidebarTabBar.showsContacts) {
                UserDefaults.standard.set($0, forKey: SidebarTabBar.showsContactsKey)
            })
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            grid.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            grid.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -24),
        ])
        view = root
        loop = ObservationLoop { [weak self] in self?.sync() }
    }

    private func addPopup(_ popup: NSPopUpButton, _ action: Selector) { popup.target = self; popup.action = action }

    @discardableResult private func addRow(_ title: String, _ control: NSView) -> NSGridRow {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        if let field = control as? NSControl { field.setAccessibilityLabel(title) }
        return grid.addRow(with: [label, control])
    }

    private func horizontal(_ controls: [NSView]) -> NSStackView {
        let group = NSStackView(views: controls)
        group.orientation = .horizontal
        group.alignment = .centerY
        group.spacing = 8
        return group
    }

    private func setUp(_ slider: NSSlider, min: Double, max: Double, action: Selector) {
        slider.minValue = min
        slider.maxValue = max
        slider.isContinuous = true
        slider.target = self
        slider.action = action
        slider.widthAnchor.constraint(equalToConstant: 170).isActive = true
    }

    private var isDark: Bool { view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    override func viewDidAppear() { super.viewDidAppear(); sync() }

    private func sync() {
        icons.selectItem(at: AppIconChoice.allCases.firstIndex(of: MacAppIcon.selected()) ?? 0)
        let tint = store.macPalette(isDark: isDark)?.accent ?? NSColor(store.theme(isDark: isDark).accent)
        modes.selectedSegmentBezelColor = tint
        for slider in [size, radius] { slider.trackFillColor = tint }
        modes.selectedSegment = NewDesignMode.allCases.firstIndex(of: store.settings.mode) ?? 0
        while accent.numberOfItems > 1 { accent.removeItem(at: accent.numberOfItems - 1) }
        for choice in NewDesignThemeCatalog.solidAccents {
            let hex = isDark ? choice.bright : choice.deep
            accent.addItem(withTitle: String(localized: choice.name))
            let color = Self.color(hex)
            accent.lastItem?.image = NSImage(size: CGSize(width: 13, height: 13), flipped: false) { bounds in
                color.setFill()
                NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
                return true
            }
        }
        let choice = store.settings.accentId.flatMap { id in
            NewDesignThemeCatalog.solidAccents.firstIndex { $0.id == id }
        }
        accent.selectItem(at: choice.map { $0 + 1 } ?? 0)
        syncWallpaper()
        size.doubleValue = MacChatAppearance.fontSize
        radius.doubleValue = MacChatAppearance.cornerRadius
        sizeValue.stringValue = String(localized: "\(size.integerValue) pt")
        radiusValue.stringValue = String(localized: "\(radius.integerValue) pt")
        size.setAccessibilityLabel(String(localized: "Message Text Size"))
        radius.setAccessibilityLabel(String(localized: "Bubble Corner Radius"))
        emoji.state = MediaPreferences.showsLargeEmoji ? .on : .off
        edges.state = MediaPreferences.pagesByClick ? .on : .off
        for (feature, check) in features { check.state = power[isOn: feature] ? .on : .off }
    }

    @objc private func pickMode() {
        let all = NewDesignMode.allCases
        if all.indices.contains(modes.selectedSegment) {
            store.settings.mode = all[modes.selectedSegment]
        }
    }

    @objc private func pickIcon() {
        let choices = AppIconChoice.allCases
        if choices.indices.contains(icons.indexOfSelectedItem) { MacAppIcon.select(choices[icons.indexOfSelectedItem]) }
    }

    @objc private func pickAccent() {
        let index = accent.indexOfSelectedItem - 1
        let choices = NewDesignThemeCatalog.solidAccents
        if choices.indices.contains(index) {
            store.settings.selectAccent(choices[index])
        } else {
            store.settings.accentId = nil
            store.settings.customAccentHex = nil
        }
    }

    @objc private func setTextSize() {
        UserDefaults.standard.set(size.doubleValue.rounded(), forKey: MacChatAppearance.fontKey)
        sizeValue.stringValue = String(localized: "\(Int(size.doubleValue.rounded())) pt")
    }

    @objc private func setRadius() {
        UserDefaults.standard.set(radius.doubleValue.rounded(), forKey: MacChatAppearance.cornerKey)
        radiusValue.stringValue = String(localized: "\(Int(radius.doubleValue.rounded())) pt")
    }

    @objc private func setEmoji() { UserDefaults.standard.set(emoji.state == .on, forKey: MediaPreferences.largeEmoji) }
    @objc private func setEdges() { UserDefaults.standard.set(edges.state == .on, forKey: MediaPreferences.tapToShowNextMedia) }
    @objc private func setPower(_ sender: NSButton) {
        if let feature = features.first(where: { $0.1 === sender })?.0 { power[isOn: feature] = sender.state == .on }
    }

    private static func color(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    private func syncWallpaper() {
        wallpaper.removeAllItems()
        func option(_ title: String, _ id: String) {
            wallpaper.addItem(withTitle: title)
            wallpaper.lastItem?.representedObject = id
        }
        option(String(localized: "Theme Default"), "default")
        wallpaper.menu?.addItem(.separator())
        for preset in NewDesignWallpaperCatalog.all {
            option(String(localized: preset.name), preset.id)
        }
        let id: String
        var photoOptions: (Bool, Bool)?
        switch store.settings.wallpaper {
        case nil: id = "default"
        case .plain: id = NewDesignWallpaperCatalog.noneId
        case .preset(let presetId): id = presetId
        case .photo(_, let blurred, let dimmed):
            id = "photo"
            photoOptions = (blurred, dimmed)
            option(String(localized: "Custom Photo"), id)
        }
        wallpaper.menu?.addItem(.separator())
        option(String(localized: "Choose Photo…"), "choose")
        wallpaper.selectItem(at: wallpaper.indexOfItem(withRepresentedObject: id))
        wallpaper.setAccessibilityLabel(String(localized: "Chat Background"))
        blur.isHidden = photoOptions == nil
        dim.isHidden = photoOptions == nil
        blur.state = photoOptions?.0 == true ? .on : .off
        dim.state = photoOptions?.1 == true ? .on : .off
    }

    @objc private func pickWallpaper() {
        guard let id = wallpaper.selectedItem?.representedObject as? String else { return }
        importing?.cancel()
        switch id {
        case "default": store.settings.wallpaper = nil
        case "choose": choosePhoto()
        case NewDesignWallpaperCatalog.noneId: store.settings.selectWallpaperOnly(.plain)
        default: store.settings.selectWallpaperOnly(.preset(id))
        }
    }

    @objc private func photoOptions() {
        guard case .photo(let file, _, _) = store.settings.wallpaper else { return }
        store.settings.wallpaper = .photo(file: file, blurred: blur.state == .on, dimmed: dim.state == .on)
    }

    private func choosePhoto() {
        guard let window = view.window else { return }
        syncWallpaper()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.importing?.cancel()
            self.importing = Task { [weak self] in
                guard let self else { return }
                var file: String?
                do {
                    let data = try await Self.readPhoto(url)
                    try Task.checkCancellation()
                    let name = try await store.importPhoto(data)
                    file = name
                    try await store.persistPhoto(file: name)
                    try Task.checkCancellation()
                    store.settings.selectWallpaperOnly(.photo(file: name, blurred: false, dimmed: false))
                } catch {
                    if let file { store.discardPhotos([file]) }
                    if !Task.isCancelled, let window = view.window {
                        _ = await NSAlert(error: error).beginSheetModal(for: window)
                    }
                }
            }
        }
    }

    @concurrent private static func readPhoto(_ url: URL) async throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    isolated deinit { loop?.cancel(); importing?.cancel() }
}

@MainActor
private final class AppearanceSettingsView: NSView {
    var changed: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        changed?()
    }
}
