import AppKit

@MainActor
final class ChatSuggestionRow: NSTableCellView {
    var onPick: (() -> Void)?
    private let avatar = AvatarView()
    private let symbol = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(avatar)
        addSubview(symbol)
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityPerformPress() -> Bool {
        guard let onPick else { return false }
        onPick()
        return true
    }

    func show(_ item: ComposerSuggestion) {
        let primaryAttrs: [NSAttributedString.Key: Any] = [
            .font: MacTypography.chatListTitle, .foregroundColor: NSColor.labelColor,
        ]
        let mutedAttrs: [NSAttributedString.Key: Any] = [
            .font: MacTypography.body, .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let text = NSMutableAttributedString()
        switch item {
        case .member(let member):
            let title = member.token
            let detail = member.name.isEmpty ? "" : member.address
            avatar.showProfile(id: member.id, name: title, coreColor: member.color, picture: member.avatarPath)
            avatar.isHidden = false
            symbol.isHidden = true
            text.append(NSAttributedString(string: title, attributes: primaryAttrs))
            if !detail.isEmpty { text.append(NSAttributedString(string: "  " + detail, attributes: mutedAttrs)) }
        case .search(let kind):
            let title = String(localized: kind.title)
            let detail = "@\(kind.rawValue)"
            symbol.image = NSImage(systemSymbolName: kind == .gif ? "film" : "photo", accessibilityDescription: nil)
            symbol.contentTintColor = .controlAccentColor
            symbol.symbolConfiguration = .init(pointSize: 16, weight: .medium)
            avatar.isHidden = true
            symbol.isHidden = false
            text.append(NSAttributedString(string: title, attributes: primaryAttrs))
            text.append(NSAttributedString(string: "  " + detail, attributes: mutedAttrs))
        case .command(let command):
            if let bot = command.bot {
                avatar.showProfile(id: bot.id, name: bot.token, coreColor: bot.color, picture: bot.avatarPath)
                avatar.isHidden = false
            } else {
                avatar.isHidden = true
            }
            symbol.isHidden = true
            text.append(NSAttributedString(string: "/\(command.name)", attributes: primaryAttrs))
            if let args = command.args, !args.isEmpty {
                text.append(NSAttributedString(string: " " + args, attributes: mutedAttrs))
            }
            if !command.description.isEmpty {
                text.append(NSAttributedString(string: "  " + command.description, attributes: mutedAttrs))
            }
        case .commandOption(let option):
            if let bot = option.command.bot {
                avatar.showProfile(id: bot.id, name: bot.token, coreColor: bot.color, picture: bot.avatarPath)
                avatar.isHidden = false
            } else {
                avatar.isHidden = true
            }
            symbol.isHidden = true
            text.append(NSAttributedString(string: "/\(option.command.name) ", attributes: mutedAttrs))
            text.append(NSAttributedString(string: option.value, attributes: primaryAttrs))
        }
        label.attributedStringValue = text
        setAccessibilityLabel(text.string)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        avatar.frame = CGRect(x: 6, y: floor(bounds.midY - 14), width: 28, height: 28)
        symbol.frame = avatar.frame
        let labelX: CGFloat = avatar.isHidden && symbol.isHidden ? 10 : 44
        label.frame = CGRect(x: labelX, y: floor(bounds.midY - 9), width: max(0, bounds.width - labelX - 6), height: 18)
    }
}
