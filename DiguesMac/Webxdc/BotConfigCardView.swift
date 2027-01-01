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
    private static let verticalGap: CGFloat = 8
    private static let buttonHeight: CGFloat = 36
    private static let edgeBleed: CGFloat = 11
    private static let titleFont = MacTypography.chatHeaderTitle
    private static let noticeFont = MacTypography.chatListDate
    private static let closedFont = MacTypography.chatListDate
    private static let buttonFont = MacTypography.chatHeaderTitle

    private let avatar = AvatarView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let closedLabel = NSTextField(labelWithString: String(localized: "Closed"))
    private let actionDivider = NSView()
    private let openButton = NSButton()
    private var currentStyle: Style?
    var onOpen: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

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

        actionDivider.wantsLayer = true

        openButton.title = String(localized: "Open settings")
        openButton.font = Self.buttonFont
        openButton.isBordered = false
        openButton.wantsLayer = true
        openButton.target = self
        openButton.action = #selector(openPressed)
        openButton.setAccessibilityLabel(String(localized: "Open settings"))

        for child in [avatar, titleLabel, noticeLabel, closedLabel, actionDivider, openButton] {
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
            let hairline: NSColor =
                style.dark
                ? NSColor.white.withAlphaComponent(0.12)
                : NSColor(srgbRed: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: 0.14)
            actionDivider.layer?.backgroundColor = hairline.cgColor
            actionDivider.isHidden = openButton.isHidden
            openButton.layer?.backgroundColor = NSColor.clear.cgColor
            openButton.attributedTitle = NSAttributedString(
                string: String(localized: "Open settings"),
                attributes: [
                    .font: Self.buttonFont,
                    .foregroundColor: style.accent,
                ]
            )
        }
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
            actionDivider.isHidden = true
            let closedHeight = ceil(Self.closedFont.ascender - Self.closedFont.descender + Self.closedFont.leading)
            closedLabel.frame = CGRect(x: 0, y: y, width: width, height: closedHeight)
        } else {
            actionDivider.isHidden = false
            actionDivider.frame = CGRect(x: -Self.edgeBleed, y: y, width: width + Self.edgeBleed * 2, height: 1)
            openButton.frame = CGRect(
                x: -Self.edgeBleed, y: y + 1, width: width + Self.edgeBleed * 2, height: Self.buttonHeight - 1)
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
