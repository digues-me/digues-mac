import AppKit
import Chatmail

@MainActor
struct SidebarColors: Equatable {
    let accent: NSColor
    let selection: NSColor
    let selectedText: NSColor
    let title: NSColor
    let secondary: NSColor
    let icon: NSColor
    let rowText: NSColor
    let pin: NSColor
    let separator: NSColor
    let badge: NSColor
    let badgeText: NSColor
    let mutedBadge: NSColor
    let mutedBadgeText: NSColor
    /// Selected tab and toolbar symbols.
    let tint: NSColor
    let card: NSColor

    init(_ theme: DiguesTheme, palette: MacPalette? = nil) {
        let accent = palette?.accent ?? NSColor(theme.accent)
        let selectedText = palette?.selectionText ?? NSColor(DiguesTheme.textColor(over: [theme.accent]))
        self.accent = accent
        self.selectedText = selectedText
        selection = palette?.selection ?? accent
        title = palette?.text ?? NSColor(theme.chatList.titleText)
        secondary = palette?.secondary ?? NSColor(theme.chatList.timestampText)
        icon = palette?.icon ?? NSColor(theme.chatList.mutedIcon)
        rowText = palette?.rowText ?? NSColor(theme.chatList.previewText)
        pin = palette?.pin ?? NSColor(theme.chatList.pinnedIcon)
        separator = palette?.separator ?? NSColor(theme.list.separator)
        badge = palette?.badge ?? accent
        badgeText = palette?.list ?? selectedText
        mutedBadge = palette?.mutedBadge ?? NSColor(theme.chatList.unreadBadgeMutedBackground)
        mutedBadgeText =
            palette?.list ?? NSColor(DiguesTheme.textColor(over: [theme.chatList.unreadBadgeMutedBackground]))
        tint = accent
        card = palette?.list ?? NSColor(theme.chatList.background)
    }

    static let initial = SidebarColors(DiguesThemePreset.classic.theme)
}

@MainActor
protocol SidebarThemedCell: NSView {
    var colors: SidebarColors { get set }
}

/// One chat in the sidebar. Fixed geometry: every row is the same height whatever it shows, so nothing shifts.
@MainActor
final class ChatListCellView: NSTableCellView, SidebarThemedCell {
    static let identifier = NSUserInterfaceItemIdentifier("ChatListCell")

    private let avatar = AvatarView()
    private let title = NSTextField(labelWithString: "")
    private let deviceBadge = NSImageView()
    private let muteIcon = NSImageView()
    private let deliveryStatus = DeliveryStatusView()
    private let date = NSTextField(labelWithString: "")
    private let sender = NSTextField(labelWithString: "")
    private let lockIcon = NSImageView()
    private let preview = NSTextField(wrappingLabelWithString: "")
    let tagStrip = FolderTagStrip()
    private let mediaThumb = ChatListMediaThumbView()
    private let badge = UnreadBadge()
    private let pin = NSImageView()
    var menuForCell: ((ChatListCellView) -> NSMenu?)?
    private var item: ChatListItem?
    private var accountId: Int?
    private var isLocked = false
    private var mediaPreview: ChatListMediaPreview?
    private var selfName: String?
    private var tags: [ChatFolder] = []
    private var thumbTask: Task<Void, Never>?
    private static let thumbSide: CGFloat = 15
    private static let thumbGap: CGFloat = 5
    private static let lockIconWidth: CGFloat = 12
    private static let lockIconGap: CGFloat = 4
    var colors = SidebarColors.initial {
        didSet {
            deliveryStatus.colors = colors
            badge.colors = colors
            tagStrip.colors = colors
            applyColors()
        }
    }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
        title.font = MacTypography.chatListTitle
        title.lineBreakMode = .byTruncatingTail
        date.font = MacTypography.chatListDate
        date.alignment = .right
        sender.font = MacTypography.chatListPreview
        sender.lineBreakMode = .byTruncatingTail
        preview.font = MacTypography.chatListPreview
        preview.maximumNumberOfLines = 2
        preview.lineBreakMode = .byTruncatingTail
        preview.cell?.truncatesLastVisibleLine = true

        deviceBadge.image = NSImage(
            systemSymbolName: "checkmark.seal.fill", accessibilityDescription: String(localized: "Verified"))
        deviceBadge.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        deviceBadge.isHidden = true

        muteIcon.image = NSImage(
            systemSymbolName: "bell.slash.fill", accessibilityDescription: String(localized: "Muted"))
        muteIcon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        muteIcon.isHidden = true

        lockIcon.image = NSImage(
            systemSymbolName: "lock.fill", accessibilityDescription: String(localized: "Locked chat"))
        lockIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        lockIcon.isHidden = true

        pin.image = Self.pinImage
        pin.imageScaling = .scaleNone

        tagStrip.isHidden = true
        for view in [
            avatar, title, deviceBadge, muteIcon, deliveryStatus, date, sender, lockIcon, preview, tagStrip, mediaThumb, badge,
            pin,
        ]
            as [NSView]
        {
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { nil }

    /// The filled pin leaning 45° with its head up and to the right, as a template so it takes the tint.
    private static let pinImage: NSImage? = {
        guard
            let symbol = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: String(localized: "Pinned"))?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        else { return nil }
        let side: CGFloat = 16
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX, yBy: rect.midY)
            transform.rotate(byDegrees: -45)
            transform.concat()
            symbol.draw(
                in: CGRect(
                    x: -symbol.size.width / 2, y: -symbol.size.height / 2, width: symbol.size.width,
                    height: symbol.size.height))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = String(localized: "Pinned")
        return image
    }()

    func configure(
        _ item: ChatListItem, accountId: Int? = nil, selfName: String? = nil,
        mediaPreview: ChatListMediaPreview? = nil, tags: [ChatFolder] = [], isLocked: Bool = false
    ) {
        self.item = item
        self.accountId = accountId
        self.isLocked = isLocked
        self.selfName = selfName
        self.mediaPreview = isLocked ? nil : mediaPreview
        self.tags = tags
        tagStrip.tags = tags
        tagStrip.isHidden = tags.isEmpty
        avatar.show(item, accountId: accountId, animateIdle: true)
        title.stringValue = item.name
        deviceBadge.isHidden = !item.isDeviceTalk
        muteIcon.isHidden = !item.isMuted
        lockIcon.isHidden = !isLocked
        // Saved messages stay on this device. Drafts and locked chats show no delivery receipt.
        deliveryStatus.status =
            (isLocked || item.isSelfTalk || isDraft) ? nil : MessageDeliveryStatus(coreState: item.summaryStatus)
        date.stringValue = (!isLocked && isDraft) ? "" : item.lastUpdatedDate.map { ChatListDate.format($0) } ?? ""
        badge.count = item.freshMessageCounter
        badge.isMuted = item.isMuted
        pin.isHidden = !item.isPinned || item.freshMessageCounter > 0
        updateMediaThumb()
        applyColors()
        needsLayout = true
    }

    private var showsMediaThumb: Bool {
        !isLocked && mediaPreview != nil && !isDraft && actionPreview == nil
    }

    private func updateMediaThumb() {
        thumbTask?.cancel()
        thumbTask = nil
        guard showsMediaThumb, let mediaPreview else {
            mediaThumb.isHidden = true
            mediaThumb.show(image: nil, showsPlayIcon: false)
            return
        }
        mediaThumb.isHidden = false
        if let entry = ChatListThumbnailCache.cached(mediaPreview.file) {
            mediaThumb.show(image: entry.image, showsPlayIcon: mediaPreview.showsPlayIcon)
            return
        }
        mediaThumb.show(image: nil, showsPlayIcon: mediaPreview.showsPlayIcon)
        guard !ChatListThumbnailCache.hasFailed(mediaPreview.file) else { return }
        let targetFile = mediaPreview.file
        let isVideo = mediaPreview.isVideo
        let showsPlay = mediaPreview.showsPlayIcon
        thumbTask = Task { [weak self] in
            let entry = await ChatListThumbnailCache.load(targetFile, isVideo: isVideo)
            guard !Task.isCancelled, let self, self.mediaPreview?.file == targetFile, self.showsMediaThumb else { return }
            self.mediaThumb.show(image: entry?.image, showsPlayIcon: showsPlay)
        }
    }

    override func accessibilityLabel() -> String? {
        ([title.stringValue, preview.stringValue, date.stringValue] + tags.map(\.title))
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    override func accessibilityPerformPress() -> Bool {
        guard let table = enclosingScrollView?.documentView as? NSTableView else { return false }
        let index = table.row(for: self)
        guard index >= 0 else { return false }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = menuForCell?(self) else { return false }
        Task { @MainActor [weak self] in
            guard let self, window != nil else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        }
        return true
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private var isSelected: Bool { backgroundStyle == .emphasized }

    private func applyColors() {
        title.textColor = isSelected ? colors.selectedText : colors.title
        date.textColor = isSelected ? colors.selectedText : colors.rowText
        deviceBadge.contentTintColor = isSelected ? colors.selectedText : colors.accent
        muteIcon.contentTintColor = isSelected ? colors.selectedText.withAlphaComponent(0.75) : colors.icon
        lockIcon.contentTintColor = isSelected ? colors.selectedText : colors.rowText
        pin.contentTintColor = isSelected ? colors.selectedText : colors.pin
        deliveryStatus.isSelected = isSelected
        badge.isSelected = isSelected
        tagStrip.isSelected = isSelected
        let hasTags = !tags.isEmpty
        let showsSeparateSender = !isLocked && senderOnOwnLine && !hasTags
        sender.stringValue = showsSeparateSender ? item?.summaryText1 ?? "" : ""
        sender.textColor = isSelected ? colors.selectedText : colors.title
        sender.isHidden = !showsSeparateSender
        preview.maximumNumberOfLines = (isLocked || showsSeparateSender || hasTags) ? 1 : 2
        preview.attributedStringValue = previewText
        mediaThumb.setPlaceholderColor(
            isSelected ? colors.selectedText.withAlphaComponent(0.2) : colors.rowText.withAlphaComponent(0.16))
    }

    /// Core puts its translated "Draft" (or the sender) in summaryText1; the state tells a draft apart.
    private var isDraft: Bool { item?.summaryStatus == 19 }  // DC_STATE_OUT_DRAFT

    /// Groups name the sender on a line of its own, above a one-line message; known subbots omit the parent bot name.
    private var senderOnOwnLine: Bool {
        guard let item, !isDraft, !item.summaryText1.isEmpty, actionPreview == nil else { return false }
        if item.chatType == "Group", let accountId,
            BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: item.id)
        {
            return false
        }
        return item.chatType != "Single"
    }

    private func cleanedSummaryText(_ item: ChatListItem) -> String {
        let isOutgoing = (18...28).contains(item.summaryStatus)  // DC_STATE_OUT_*
        guard !isDraft, !isOutgoing else { return item.summaryText2 }
        let cleans = UserDefaults.standard.bool(forKey: PastedLinkCleaner.receivedKey)
        return PastedLinkCleaner.cleanedShown(item.summaryText2, enabled: cleans) ?? item.summaryText2
    }

    /// `/me waves` reads "Name waves". Core's prefix is "Me" for our own messages and empty for the peer's in a 1:1 chat.
    private var actionPreview: String? {
        guard let item, !isDraft else { return nil }
        let isOutgoing = (18...28).contains(item.summaryStatus)  // DC_STATE_OUT_*
        let name = isOutgoing ? selfName ?? item.summaryText1 : item.summaryText1.isEmpty ? item.name : item.summaryText1
        return MessageMarkup.actionPreview(cleanedSummaryText(item), by: name)
    }

    private var previewText: NSAttributedString {
        let body = isSelected ? colors.selectedText : colors.rowText
        guard let item else { return NSAttributedString() }
        if isLocked {
            return NSAttributedString(
                string: String(localized: "Locked chat"),
                attributes: [.font: MacTypography.chatListPreview, .foregroundColor: body])
        }
        if let actionPreview {
            let font = NSFontManager.shared.convert(MacTypography.chatListPreview, toHaveTrait: .italicFontMask)
            return NSAttributedString(string: actionPreview, attributes: [.font: font, .foregroundColor: body])
        }
        let text = NSMutableAttributedString()
        // Only a draft (or a group sender collapsed onto the preview line for folder tags) keeps an inline prefix.
        if isDraft, !item.summaryText1.isEmpty {
            let prefix = isSelected ? colors.selectedText : NSColor.systemRed
            text.append(NSAttributedString(string: item.summaryText1 + ": ", attributes: [.foregroundColor: prefix]))
        } else if !tags.isEmpty, senderOnOwnLine {
            let prefix = isSelected ? colors.selectedText : colors.title
            text.append(NSAttributedString(string: item.summaryText1 + ": ", attributes: [.foregroundColor: prefix]))
        } else if item.summaryText1.isEmpty, item.isContactRequest {
            let prefix = isSelected ? colors.selectedText : colors.accent
            text.append(
                NSAttributedString(
                    string: String(localized: "Contact request") + ": ", attributes: [.foregroundColor: prefix]))
        }
        // Core joins a summary's lines with spaces, so later `>` quote markers land mid-line; drop them too.
        let summary = MessageMarkup.preview(cleanedSummaryText(item)).replacingOccurrences(of: " > ", with: " ")
        text.append(NSAttributedString(string: summary, attributes: [.foregroundColor: body]))
        text.addAttribute(.font, value: MacTypography.chatListPreview, range: NSRange(location: 0, length: text.length))
        if showsMediaThumb {
            let paragraph = NSMutableParagraphStyle()
            paragraph.firstLineHeadIndent = Self.thumbSide + Self.thumbGap
            paragraph.lineBreakMode = .byWordWrapping
            text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        }
        return text
    }

    override func layout() {
        super.layout()
        let rtl = isRTL
        title.alignment = rtl ? .right : .left
        date.alignment = rtl ? .left : .right
        sender.alignment = rtl ? .right : .left
        preview.alignment = rtl ? .right : .left

        let inset = MacMetrics.chatListInset
        let size = MacMetrics.chatListAvatar
        avatar.frame = flipFrameForRTL(CGRect(x: inset, y: inset, width: size, height: size))
        let textX = inset * 2 + size
        let right = bounds.width - 9

        let dateWidth = date.stringValue.isEmpty ? 0 : ceil(date.fittingSize.width)
        // Labels pad their text by 2 pt; shift so the time's last digit lines up with the badge edge.
        date.frame = flipFrameForRTL(CGRect(x: right - dateWidth + 2, y: 10, width: dateWidth, height: 17))

        var topRightLimit = dateWidth > 0 ? (right - dateWidth - 6) : right
        if !deliveryStatus.isHidden {
            let statusWidth = deliveryStatus.intrinsicWidth
            let statusX = topRightLimit - statusWidth
            deliveryStatus.frame = flipFrameForRTL(CGRect(x: statusX, y: 12, width: statusWidth, height: 13))
            topRightLimit = statusX - 4
        }

        // Reserve space after the title text for inline badges (verified device, muted speaker).
        var titleIconsWidth: CGFloat = 0
        if !deviceBadge.isHidden { titleIconsWidth += 17 }
        if !muteIcon.isHidden { titleIconsWidth += 16 }
        let maxTitleWidth = max(0, topRightLimit - textX - titleIconsWidth)
        let naturalTitleWidth = ceil(title.fittingSize.width)
        let usedTitleWidth = min(maxTitleWidth, naturalTitleWidth)
        let titleRect = CGRect(x: textX, y: 8, width: usedTitleWidth, height: 19)
        title.frame = flipFrameForRTL(titleRect)

        var iconX = textX + usedTitleWidth + 2
        // Icons centre on the name's capitals, not on its line box, which carries the descender below.
        let capsMid =
            titleRect.minY + 1 + ceil(MacTypography.chatListTitle.ascender) - MacTypography.chatListTitle.capHeight / 2
        if !deviceBadge.isHidden {
            deviceBadge.frame = flipFrameForRTL(CGRect(x: iconX, y: round(capsMid - 8), width: 14, height: 14))
            iconX += 17
        }
        if !muteIcon.isHidden {
            muteIcon.frame = flipFrameForRTL(CGRect(x: iconX, y: round(capsMid - 8), width: 14, height: 14))
        }

        let badgeSize = badge.isHidden ? .zero : badge.fittingSize
        badge.frame = flipFrameForRTL(
            CGRect(x: right - badgeSize.width, y: 40, width: badgeSize.width, height: badgeSize.height))
        pin.frame = flipFrameForRTL(CGRect(x: right - 16, y: 38, width: 16, height: 16))
        let trailing = badge.isHidden ? (pin.isHidden ? 0 : 22) : badgeSize.width + 6
        let previewWidth = max(0, right - trailing - textX)
        let previewMinY: CGFloat
        if isLocked {
            let lockY: CGFloat = 30
            lockIcon.frame = flipFrameForRTL(CGRect(x: textX, y: lockY, width: Self.lockIconWidth, height: 14))
            let lockedTextX = textX + Self.lockIconWidth + Self.lockIconGap
            let lockedWidth = max(0, right - trailing - lockedTextX)
            preview.frame = flipFrameForRTL(CGRect(x: lockedTextX, y: 29, width: lockedWidth, height: 17))
            if !tags.isEmpty {
                tagStrip.frame = flipFrameForRTL(CGRect(x: textX, y: 48, width: previewWidth, height: 15))
            }
            previewMinY = 29
        } else if !tags.isEmpty {
            preview.frame = flipFrameForRTL(CGRect(x: textX, y: 29, width: previewWidth, height: 17))
            tagStrip.frame = flipFrameForRTL(CGRect(x: textX, y: 48, width: previewWidth, height: 15))
            previewMinY = 29
        } else if senderOnOwnLine {
            sender.frame = flipFrameForRTL(CGRect(x: textX, y: 29, width: previewWidth, height: 17))
            preview.frame = flipFrameForRTL(CGRect(x: textX, y: 46, width: previewWidth, height: 17))
            previewMinY = 46
        } else {
            preview.frame = flipFrameForRTL(CGRect(x: textX, y: 29, width: previewWidth, height: 34))
            previewMinY = 29
        }
        if showsMediaThumb {
            mediaThumb.frame = flipFrameForRTL(
                CGRect(x: textX, y: previewMinY + 1, width: Self.thumbSide, height: Self.thumbSide))
        }
    }
}

/// Miniature square media thumbnail (2pt corner radius, optional centered play icon) for Mac chat list rows.
@MainActor
private final class ChatListMediaThumbView: NSView {
    private let playIcon = NSImageView()
    private let scrim = NSView()
    private var placeholderColor: NSColor = .labelColor.withAlphaComponent(0.1)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 2
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill

        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        scrim.isHidden = true
        addSubview(scrim)

        playIcon.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .bold))
        playIcon.contentTintColor = .white
        playIcon.imageScaling = .scaleNone
        playIcon.isHidden = true
        addSubview(playIcon)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    func setPlaceholderColor(_ color: NSColor) {
        placeholderColor = color
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.backgroundColor = placeholderColor.cgColor
    }

    func show(image: CGImage?, showsPlayIcon: Bool) {
        layer?.contents = image
        scrim.isHidden = !showsPlayIcon
        playIcon.isHidden = !showsPlayIcon
    }

    override func layout() {
        super.layout()
        scrim.frame = bounds
        playIcon.frame = bounds.offsetBy(dx: 0.5, dy: 0)
    }
}

/// Crisp vector delivery indicator (clock, single check, double check, or failed exclamation) for outgoing rows.
@MainActor
final class DeliveryStatusView: NSView {
    var status: MessageDeliveryStatus? {
        didSet {
            isHidden = status == nil
            needsDisplay = true
        }
    }
    var isSelected = false { didSet { needsDisplay = true } }
    var colors = SidebarColors.initial { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    /// The iPhone's chat list receipt is 11 pt (`CheckmarksView` in `.chatList`).
    private static let size: CGFloat = 11

    var intrinsicWidth: CGFloat { status.map { ReceiptGlyph.width($0, context: .list, size: Self.size) } ?? 0 }

    init() {
        super.init(frame: .zero)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let status, let context = NSGraphicsContext.current?.cgContext else { return }
        let tint: NSColor = isSelected ? colors.selectedText : colors.accent
        let clock: NSColor = isSelected ? colors.selectedText.withAlphaComponent(0.85) : colors.secondary
        ReceiptGlyph.draw(
            status, context: .list, size: Self.size, in: CGRect(x: 0, y: 0, width: bounds.width, height: 13),
            color: tint, clockColor: clock, failedColor: isSelected ? colors.selectedText : .systemRed, in: context)
    }
}

/// The unread count on chat rows and the smaller red count on the Chats tab.
@MainActor
final class UnreadBadge: NSView {
    enum Style { case row, tab }
    private let style: Style
    private let label = NSTextField(labelWithString: "")
    private static let font = NSFont.systemFont(ofSize: 11, weight: .medium)

    var count = 0 {
        didSet {
            label.stringValue = count > 999 ? "999+" : "\(count)"
            isHidden = count <= 0
        }
    }
    var isMuted = false { didSet { updateColors() } }
    var isSelected = false { didSet { updateColors() } }
    var colors = SidebarColors.initial { didSet { updateColors() } }

    init(style: Style = .row) {
        self.style = style
        super.init(frame: .zero)
        label.font = Self.font
        label.alignment = .center
        addSubview(label)
        isHidden = true
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    private func updateColors() {
        label.textColor =
            style == .tab ? .white : isSelected ? colors.selection : isMuted ? colors.mutedBadgeText : colors.badgeText
        needsDisplay = true
    }

    override var fittingSize: NSSize {
        let text = label.intrinsicContentSize
        if style == .tab { return NSSize(width: max(16, ceil(text.width) + 6), height: 16) }
        let height = ceil(Self.font.ascender - Self.font.descender) + 7
        return NSSize(width: max(height, CGFloat(label.stringValue.count) * 10 - 3, ceil(text.width) + 8), height: height)
    }

    override func layout() {
        super.layout()
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let fill: NSColor =
            if style == .tab { .chatListColor(dark: 0xEF5B5B, light: 0xFF3B30) } else {
                isSelected ? colors.selectedText : isMuted ? colors.mutedBadge : colors.badge
            }
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

/// Selection, keyboard and drag feedback share one plate behind the row's content.
@MainActor
final class ChatListRowView: NSTableRowView {
    var colors = SidebarColors.initial {
        didSet {
            guard colors != oldValue else { return }
            for case let cell as any SidebarThemedCell in subviews { cell.colors = colors }
            updatePlate()
            needsDisplay = true
        }
    }
    var isSearchResult = false { didSet { updatePlate() } }
    var isArchive = false { didSet { updatePlate() } }
    var isKeyboardHighlighted = false {
        didSet {
            guard isKeyboardHighlighted != oldValue else { return }
            updatePlate(animated: true)
            adjacentRow(-1)?.needsDisplay = true
        }
    }
    var separatorX: CGFloat? { didSet { if separatorX != oldValue { needsDisplay = true } } }

    private let plate = CALayer()
    private var hasLaidOut = false
    private var plates: RevealPlatesView?
    private(set) var revealOffset: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        plate.cornerRadius = 14
        plate.cornerCurve = .continuous
        plate.opacity = 0
        layer?.insertSublayer(plate, at: 0)
    }

    required init?(coder: NSCoder) { nil }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? any SidebarThemedCell)?.colors = colors
    }

    override var isNextRowSelected: Bool { didSet { needsDisplay = true } }
    override var isSelected: Bool { didSet { if oldValue != isSelected { updatePlate(animated: true) } } }
    override var isTargetForDropOperation: Bool {
        didSet {
            guard oldValue != isTargetForDropOperation else { return }
            updatePlate(animated: true)
            adjacentRow(-1)?.needsDisplay = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hasLaidOut = false
        updatePlate()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePlate()
    }

    private func updatePlate(animated: Bool = false) {
        let selected = isSelected && !isArchive
        let opacity: Float = selected || isKeyboardHighlighted || isTargetForDropOperation ? 1 : 0
        let from = plate.presentation()?.opacity ?? plate.opacity
        let needsFade = animated && hasLaidOut && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if opacity > 0 {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                plate.backgroundColor = (selected && !isSearchResult ? colors.selection : colors.separator).cgColor
            }
        }
        if opacity != plate.opacity && needsFade {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = opacity
            fade.duration = 0.2
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            plate.add(fade, forKey: "opacity")
        } else if !needsFade {
            plate.removeAnimation(forKey: "opacity")
        }
        plate.opacity = opacity
        CATransaction.commit()
        needsDisplay = true
    }

    private func adjacentRow(_ delta: Int) -> ChatListRowView? {
        guard let table = enclosingScrollView?.documentView as? NSTableView else { return nil }
        let index = table.row(for: self)
        guard index >= 0, (0..<table.numberOfRows).contains(index + delta) else { return nil }
        return table.rowView(atRow: index + delta, makeIfNecessary: false) as? ChatListRowView
    }

    override func layout() {
        super.layout()
        layoutReveal(animated: false)
        hasLaidOut = window != nil
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard let separatorX, !isSelected, !isNextRowSelected, !isKeyboardHighlighted, !isTargetForDropOperation,
            revealOffset == 0
        else { return }
        if let next = adjacentRow(1), next.isTargetForDropOperation || next.isKeyboardHighlighted || next.revealOffset != 0 {
            return
        }
        colors.separator.setFill()
        flipFrameForRTL(CGRect(x: separatorX, y: bounds.height - 1, width: bounds.width - separatorX, height: 1)).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {}

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        isTargetForDropOperation = true
        return super.draggingEntered(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        isTargetForDropOperation = false
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        isTargetForDropOperation = false
        super.draggingEnded(sender)
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSearchResult || !isSelected ? .normal : super.interiorBackgroundStyle
    }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    func beginReveal(_ actions: RevealSet) {
        let view = plates ?? RevealPlatesView()
        view.actions = actions
        if plates == nil {
            plates = view
            addSubview(view, positioned: .above, relativeTo: nil)
        }
    }

    func setReveal(_ offset: CGFloat, animated: Bool, closing: Bool = false) {
        guard plates != nil else { return }
        if (revealOffset == 0) != (offset == 0) {
            needsDisplay = true
            adjacentRow(-1)?.needsDisplay = true
        }
        revealOffset = offset
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.2 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layoutReveal(animated: animate)
        } completionHandler: { [weak self] in
            guard closing else { return }
            Task { @MainActor in
                guard let self, self.revealOffset == 0 else { return }
                self.plates?.removeFromSuperview()
                self.plates = nil
            }
        }
    }

    private func layoutReveal(animated: Bool) {
        let inset = bounds.insetBy(dx: 3, dy: 3)
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.2)
        plate.frame = inset.offsetBy(dx: revealOffset, dy: 0)
        CATransaction.commit()
        guard let plates else { return }
        for case let cell as any SidebarThemedCell in subviews {
            let origin = NSPoint(x: revealOffset, y: cell.frame.minY)
            if animated { cell.animator().setFrameOrigin(origin) } else { cell.setFrameOrigin(origin) }
        }
        if revealOffset != 0 {
            plates.show(leading: revealOffset > 0, fullSwipe: abs(revealOffset) >= bounds.width * RowRevealController.fullSwipe)
        }
        let width = min(inset.width, max(0, abs(revealOffset) - 3))
        let frame = CGRect(x: plates.leading ? inset.minX : inset.maxX - width, y: inset.minY, width: width, height: inset.height)
        if animated { plates.animator().frame = frame } else { plates.frame = frame }
    }

    func revealedAction(atWindowPoint point: NSPoint) -> RevealAction? {
        guard let plates, revealOffset != 0 else { return nil }
        return plates.action(at: plates.convert(point, from: nil))
    }
}

/// The Archived Chats link: a one-line outlined capsule with the archive icon, the title, a chevron and the
/// unread count of archived chats.
@MainActor
final class ArchiveLinkCellView: NSTableCellView, SidebarThemedCell {
    static let identifier = NSUserInterfaceItemIdentifier("ArchiveLinkCell")
    nonisolated static let height: CGFloat = 35
    private let capsule = NSView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: String(localized: "Archived Chats"))
    private let chevron = NSImageView()
    private let badge = UnreadBadge()
    var colors = SidebarColors.initial { didSet { badge.colors = colors } }
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        capsule.wantsLayer = true
        capsule.layer?.cornerRadius = 10
        capsule.layer?.borderWidth = 1
        icon.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        title.font = MacTypography.archiveLink
        for view in [icon, title, chevron] as [NSView] { view.setAccessibilityElement(false) }
        for view in [capsule, icon, title, chevron, badge] as [NSView] { addSubview(view) }
        badge.isMuted = true
    }

    required init?(coder: NSCoder) { nil }

    func configure(unread: Int) {
        badge.count = unread
        needsLayout = true
    }

    override func accessibilityLabel() -> String? {
        badge.count > 0 ? "\(title.stringValue), \(badge.count)" : title.stringValue
    }

    override func updateLayer() {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            capsule.layer?.borderColor = NSColor.separatorColor.cgColor
            capsule.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.4).cgColor
        }
        for view in [icon, chevron] { view.contentTintColor = .secondaryLabelColor }
        title.textColor = .secondaryLabelColor
        capsule.frame = CGRect(x: 5, y: 5, width: bounds.width - 10, height: bounds.height - 5)
        let iconSize = icon.intrinsicContentSize, text = title.intrinsicContentSize
        let arrow = chevron.intrinsicContentSize
        let badgeSize = badge.isHidden ? .zero : badge.fittingSize
        let total = iconSize.width + 4 + text.width + 2 + arrow.width + (badge.isHidden ? 0 : 6 + badgeSize.width)
        var x = floor(capsule.frame.midX - total / 2)
        let mid = capsule.frame.midY
        icon.frame = CGRect(x: x, y: floor(mid - iconSize.height / 2), width: iconSize.width, height: iconSize.height)
        x += iconSize.width + 4
        title.frame = CGRect(x: x, y: floor(mid - text.height / 2), width: ceil(text.width), height: text.height)
        x += ceil(text.width) + 2
        chevron.frame = CGRect(x: x, y: floor(mid - arrow.height / 2), width: arrow.width, height: arrow.height)
        badge.frame = CGRect(
            x: chevron.frame.maxX + 6, y: floor(mid - badgeSize.height / 2), width: badgeSize.width, height: badgeSize.height)
    }
}

/// Compact horizontal strip of up to 3 colored uppercase folder tag pills plus "+N" overflow, drawn directly.
@MainActor
final class FolderTagStrip: NSView {
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let maxVisible = 3

    var tags: [ChatFolder] = [] { didSet { if tags != oldValue { needsDisplay = true } } }
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    var colors = SidebarColors.initial { didSet { if colors != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !tags.isEmpty else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let visible = tags.prefix(Self.maxVisible)
        let overflow = max(0, tags.count - Self.maxVisible)
        var x: CGFloat = 0
        let gap: CGFloat = 5
        let height = bounds.height

        for folder in visible {
            guard let color = folder.color else { continue }
            let fg: NSColor = isSelected ? colors.selectedText : NSColor(color.color(isDark: dark))
            let bg: NSColor =
                isSelected ? colors.selectedText.withAlphaComponent(0.22) : NSColor(color.tagBackground(isDark: dark))
            let drawn = drawPill(text: folder.title.uppercased(), x: x, height: height, fg: fg, bg: bg)
            guard drawn > 0 else { return }
            x += drawn + gap
        }
        if overflow > 0 {
            let fg: NSColor = isSelected ? colors.selectedText : colors.secondary
            let bg: NSColor =
                isSelected ? colors.selectedText.withAlphaComponent(0.22) : colors.secondary.withAlphaComponent(0.12)
            _ = drawPill(text: "+\(overflow)", x: x, height: height, fg: fg, bg: bg)
        }
    }

    private func drawPill(text: String, x: CGFloat, height: CGFloat, fg: NSColor, bg: NSColor) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: fg]
        let size = (text as NSString).size(withAttributes: attrs)
        let pillWidth = ceil(size.width) + 8
        guard x + pillWidth <= bounds.width + 0.5 else { return 0 }
        let rect = CGRect(x: x, y: 0, width: pillWidth, height: height)
        bg.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        let textY = floor((height - size.height) / 2)
        (text as NSString).draw(at: NSPoint(x: x + 4, y: textY), withAttributes: attrs)
        return pillWidth
    }
}
