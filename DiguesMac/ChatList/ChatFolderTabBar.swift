import AppKit

/// Horizontal pill strip at the top of the chat list for switching between All Chats and custom folders.
@MainActor
final class ChatFolderTabBar: NSView {
    static let height: CGFloat = 34

    struct Pill: Equatable {
        let id: ChatFolderTabId
        let title: String
        let unread: Int
        let hasUnmuted: Bool
        let dot: ChatFolderColor?
    }

    var colors = SidebarColors.initial {
        didSet {
            guard colors != oldValue else { return }
            for view in pillViews { view.colors = colors }
        }
    }
    var onSelect: ((ChatFolderTabId) -> Void)?
    var menuFor: ((ChatFolderTabId) -> NSMenu?)?

    private let scrollView = NSScrollView()
    private let documentView = FlippedView()
    private var pillViews: [FolderPillView] = []
    private var pills: [Pill] = []
    private var selected: ChatFolderTabId = .allChats

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(String(localized: "Folders"))

        scrollView.documentView = documentView
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        addSubview(scrollView)
    }

    required init?(coder: NSCoder) { nil }

    func update(pills: [Pill], selected: ChatFolderTabId) {
        guard pills != self.pills || selected != self.selected else { return }
        let selectionChanged = selected != self.selected
        self.pills = pills
        self.selected = selected

        while pillViews.count < pills.count {
            let pillView = FolderPillView()
            pillView.colors = colors
            pillView.onPress = { [weak self] id in self?.onSelect?(id) }
            pillView.onArrow = { [weak self] delta in self?.moveSelection(delta: delta) }
            pillView.menuProvider = { [weak self] id in self?.menuFor?(id) }
            documentView.addSubview(pillView)
            pillViews.append(pillView)
        }
        while pillViews.count > pills.count {
            pillViews.removeLast().removeFromSuperview()
        }

        for (index, pill) in pills.enumerated() {
            pillViews[index].configure(pill, isSelected: pill.id == selected, colors: colors)
        }
        layoutPills()
        if selectionChanged {
            scrollSelectedIntoView()
        }
    }

    private func moveSelection(delta: Int) {
        guard !pills.isEmpty else { return }
        let current = pills.firstIndex { $0.id == selected } ?? 0
        let next = (current + delta + pills.count) % pills.count
        onSelect?(pills[next].id)
        if pillViews.indices.contains(next) {
            window?.makeFirstResponder(pillViews[next])
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        layoutPills()
    }

    private func layoutPills() {
        let inset = MacMetrics.chatListInset
        let gap: CGFloat = 6
        let pillHeight: CGFloat = 26
        let y = floor((Self.height - pillHeight) / 2)
        var x = inset
        for pillView in pillViews {
            let width = pillView.intrinsicWidth
            pillView.frame = CGRect(x: x, y: y, width: width, height: pillHeight)
            x += width + gap
        }
        let totalWidth = max(bounds.width, pillViews.isEmpty ? 0 : x - gap + inset)
        documentView.frame = CGRect(x: 0, y: 0, width: totalWidth, height: Self.height)
    }

    private func scrollSelectedIntoView() {
        guard let index = pills.firstIndex(where: { $0.id == selected }), pillViews.indices.contains(index) else { return }
        let target = pillViews[index].frame.insetBy(dx: -MacMetrics.chatListInset, dy: 0)
        documentView.scrollToVisible(target)
    }
}

@MainActor
private final class FolderPillView: NSView {
    private static let regularFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let selectedFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let dotSize: CGFloat = 7
    private static let horizontalPadding: CGFloat = 10
    private static let elementGap: CGFloat = 5

    private let dotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badge = UnreadBadge(style: .row)

    private var pill: ChatFolderTabBar.Pill?
    private var isSelected = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    var colors = SidebarColors.initial {
        didSet {
            badge.colors = colors
            applyStyle()
        }
    }
    var onPress: ((ChatFolderTabId) -> Void)?
    var onArrow: ((Int) -> Void)?
    var menuProvider: ((ChatFolderTabId) -> NSMenu?)?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.cornerCurve = .continuous

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = Self.dotSize / 2
        dotView.isHidden = true

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityElement(false)
        dotView.setAccessibilityElement(false)
        badge.setAccessibilityElement(false)

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)

        for view in [dotView, titleLabel, badge] as [NSView] {
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ pill: ChatFolderTabBar.Pill, isSelected: Bool, colors: SidebarColors) {
        self.pill = pill
        self.isSelected = isSelected
        self.colors = colors
        titleLabel.stringValue = pill.title
        dotView.isHidden = pill.dot == nil
        badge.count = pill.unread
        badge.isMuted = !pill.hasUnmuted
        badge.isSelected = isSelected
        needsLayout = true
    }

    /// Measure with the semibold font in both states so selecting a tab never shifts its neighbours.
    var intrinsicWidth: CGFloat {
        guard let pill else { return 0 }
        let savedFont = titleLabel.font
        titleLabel.font = Self.selectedFont
        let titleWidth = ceil(
            titleLabel.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: 10_000, height: 100)).width
                ?? titleLabel.intrinsicContentSize.width)
        titleLabel.font = savedFont
        var width = Self.horizontalPadding * 2 + titleWidth
        if pill.dot != nil {
            width += Self.dotSize + Self.elementGap
        }
        if !badge.isHidden {
            width += Self.elementGap + badge.fittingSize.width
        }
        return width
    }

    private func applyStyle() {
        titleLabel.font = isSelected ? Self.selectedFont : Self.regularFont
        titleLabel.textColor = isSelected ? colors.selectedText : colors.secondary
        badge.isSelected = isSelected
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isSelected {
                layer?.backgroundColor = colors.selection.cgColor
            } else if isHovered {
                layer?.backgroundColor = colors.separator.cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
            if let dot = pill?.dot {
                dotView.layer?.backgroundColor =
                    isSelected ? colors.selectedText.cgColor : NSColor(dot.color(isDark: dark)).cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        var x = Self.horizontalPadding
        if !dotView.isHidden {
            dotView.frame = CGRect(x: x, y: floor((bounds.height - Self.dotSize) / 2), width: Self.dotSize, height: Self.dotSize)
            x += Self.dotSize + Self.elementGap
        }
        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        let badgeSize = badge.isHidden ? .zero : badge.fittingSize
        let availableTitleWidth = max(
            0, bounds.width - x - Self.horizontalPadding - (badge.isHidden ? 0 : Self.elementGap + badgeSize.width))
        titleLabel.frame = CGRect(
            x: x, y: floor((bounds.height - titleHeight) / 2), width: availableTitleWidth, height: titleHeight)
        if !badge.isHidden {
            let badgeY = floor((bounds.height - badgeSize.height) / 2)
            badge.frame = CGRect(
                x: bounds.width - Self.horizontalPadding - badgeSize.width, y: badgeY, width: badgeSize.width,
                height: badgeSize.height)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let pill else { return }
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onPress?(pill.id)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let pill else { return nil }
        return menuProvider?(pill.id)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123:  // Left arrow
            onArrow?(-1)
        case 124:  // Right arrow
            onArrow?(1)
        case 49, 36, 76:  // Space / Return / Enter
            if let pill { onPress?(pill.id) }
        default:
            super.keyDown(with: event)
        }
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    override func accessibilityLabel() -> String? {
        guard let pill else { return nil }
        if pill.unread > 0 {
            return "\(pill.title), \(String(localized: "\(pill.unread) unread"))"
        }
        return pill.title
    }

    override func accessibilityValue() -> Any? {
        isSelected ? 1 : 0
    }

    override func accessibilityPerformPress() -> Bool {
        guard let pill else { return false }
        onPress?(pill.id)
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let pill, let menu = menuProvider?(pill.id) else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        return true
    }
}
