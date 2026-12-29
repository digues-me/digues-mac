import AppKit
import Chatmail

/// Native inline bubble view for `webxdc-native` `bot-config` v1 cards, opening the native bot settings sheet.
@MainActor
final class BotConfigCardView: NSView {
    struct BotIdentity: Equatable {
        let accountId: Int
        let chatId: Int
        let id: Int
        let name: String
        let coreColor: String?
        let profileImage: String?
        let avatarRev: Int?
    }

    struct Style: Equatable {
        let rect: CGRect
        let identity: BotIdentity
        let title: String
        let notice: String?
        let isClosed: Bool
        let ink: NSColor
        let secondary: NSColor
        let accent: NSColor
        let dark: Bool
    }

    private static let maxCardWidth: CGFloat = 292
    private static let avatarSize: CGFloat = 28
    private static let avatarGap: CGFloat = 10
    private static let verticalGap: CGFloat = 10
    private static let buttonHeight: CGFloat = 28
    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let noticeFont = MacTypography.chatListDate
    private static let closedFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let buttonFont = NSFont.systemFont(ofSize: 13, weight: .semibold)

    private let avatar = AvatarView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let closedLabel = NSTextField(labelWithString: String(localized: "Closed"))
    private let openButton = NSButton()
    private var currentStyle: Style?
    var onOpen: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        titleLabel.font = Self.titleFont
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isSelectable = false

        noticeLabel.font = Self.noticeFont
        noticeLabel.maximumNumberOfLines = 4
        noticeLabel.lineBreakMode = .byWordWrapping
        noticeLabel.isSelectable = false

        closedLabel.font = Self.closedFont
        closedLabel.lineBreakMode = .byTruncatingTail

        openButton.title = String(localized: "Open settings")
        openButton.font = Self.buttonFont
        openButton.isBordered = false
        openButton.wantsLayer = true
        openButton.layer?.cornerRadius = Self.buttonHeight / 2
        openButton.layer?.masksToBounds = true
        openButton.target = self
        openButton.action = #selector(openPressed)
        openButton.setAccessibilityLabel(String(localized: "Open settings"))

        for child in [avatar, titleLabel, noticeLabel, closedLabel, openButton] {
            addSubview(child)
        }
    }

    required init?(coder: NSCoder) { nil }

    static func size(for snapshot: BotConfigSnapshot, maxWidth: CGFloat) -> CGSize {
        let width = min(maxWidth, maxCardWidth)
        let titleWidth = max(1, width - avatarSize - avatarGap)
        let titleHeight = min(
            ceil(titleFont.ascender - titleFont.descender + titleFont.leading) * 2 + 2,
            measureHeight(snapshot.title, font: titleFont, width: titleWidth)
        )
        var y = max(avatarSize, titleHeight)
        if let notice = snapshot.notice, !notice.isEmpty {
            let noticeHeight = min(
                ceil(noticeFont.ascender - noticeFont.descender + noticeFont.leading) * 4 + 2,
                measureHeight(notice, font: noticeFont, width: width)
            )
            y += verticalGap + noticeHeight
        }
        if snapshot.state == .closed {
            y += verticalGap + ceil(closedFont.ascender - closedFont.descender + closedFont.leading)
        } else {
            y += verticalGap + buttonHeight
        }
        return CGSize(width: width, height: ceil(y))
    }

    private static func measureHeight(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let rect = attributed.boundingRect(
            with: CGSize(width: max(1, width), height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return ceil(rect.height)
    }

    func show(_ style: Style) {
        currentStyle = style
        avatar.showProfile(
            id: style.identity.id,
            name: style.identity.name,
            coreColor: style.identity.coreColor,
            picture: style.identity.profileImage
        )
        if let poster = BotAvatarStore.shared.avatar(
            accountId: style.identity.accountId, chatId: style.identity.chatId)?.posterImage
        {
            avatar.showPicture(poster)
        }

        titleLabel.stringValue = style.title
        titleLabel.textColor = style.ink

        if let notice = style.notice, !notice.isEmpty {
            noticeLabel.stringValue = notice
            noticeLabel.textColor = style.secondary
            noticeLabel.isHidden = false
        } else {
            noticeLabel.stringValue = ""
            noticeLabel.isHidden = true
        }

        closedLabel.textColor = style.secondary
        closedLabel.isHidden = !style.isClosed
        openButton.isHidden = style.isClosed
        applyButtonAppearance()
        needsLayout = true
    }

    private func applyButtonAppearance() {
        guard let style = currentStyle else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            openButton.layer?.backgroundColor = style.accent.cgColor
            let textColor = Self.contrastingInk(over: style.accent)
            openButton.attributedTitle = NSAttributedString(
                string: String(localized: "Open settings"),
                attributes: [
                    .font: Self.buttonFont,
                    .foregroundColor: textColor,
                ]
            )
        }
    }

    private static func contrastingInk(over background: NSColor) -> NSColor {
        guard let rgb = background.usingColorSpace(.sRGB) else { return .white }
        let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return luminance > 0.62 ? .black : .white
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyButtonAppearance()
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let titleX = Self.avatarSize + Self.avatarGap
        let titleWidth = max(1, width - titleX)
        let titleHeight = min(
            ceil(Self.titleFont.ascender - Self.titleFont.descender + Self.titleFont.leading) * 2 + 2,
            Self.measureHeight(titleLabel.stringValue, font: Self.titleFont, width: titleWidth)
        )
        let headerHeight = max(Self.avatarSize, titleHeight)
        avatar.frame = CGRect(
            x: 0, y: floor((headerHeight - Self.avatarSize) / 2), width: Self.avatarSize, height: Self.avatarSize)
        titleLabel.frame = CGRect(x: titleX, y: floor((headerHeight - titleHeight) / 2), width: titleWidth, height: titleHeight)

        var y = headerHeight
        if !noticeLabel.isHidden {
            let noticeHeight = min(
                ceil(Self.noticeFont.ascender - Self.noticeFont.descender + Self.noticeFont.leading) * 4 + 2,
                Self.measureHeight(noticeLabel.stringValue, font: Self.noticeFont, width: width)
            )
            y += Self.verticalGap
            noticeLabel.frame = CGRect(x: 0, y: y, width: width, height: noticeHeight)
            y += noticeHeight
        }

        y += Self.verticalGap
        if !closedLabel.isHidden {
            let closedHeight = ceil(Self.closedFont.ascender - Self.closedFont.descender + Self.closedFont.leading)
            closedLabel.frame = CGRect(x: 0, y: y, width: width, height: closedHeight)
        } else {
            openButton.frame = CGRect(x: 0, y: y, width: width, height: Self.buttonHeight)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if !openButton.isHidden, openButton.frame.contains(local) {
            return openButton
        }
        return nil
    }

    @objc private func openPressed() {
        onOpen?()
    }
}
