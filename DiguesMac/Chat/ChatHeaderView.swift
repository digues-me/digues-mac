import AppKit
import Chatmail
import QuartzCore

/// Two glass capsules over the top of the history: the chat (avatar, name, status) and its actions.
/// 1:1 bots with `webxdc-native` support and an avatar promote to a centered elevated portrait over a sleek pill.
/// The view itself is transparent and lets clicks outside the capsules through to the messages.
@MainActor
final class ChatHeaderView: NSView {
    static let height: CGFloat = inset + capsule + bottomInset
    static let botHeight: CGFloat = 112
    private static let inset: CGFloat = 12
    private static let bottomInset: CGFloat = 10
    private static let capsule: CGFloat = 40
    private static let botAvatarSize: CGFloat = 60

    private let titleGlass = NSGlassEffectView.chatChrome()
    private let actionsGlass = NSGlassEffectView.chatChrome()
    private let avatar = BotHeaderAvatarView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let activityIndicator = ChatActivityIndicatorView(kind: .typing, color: .controlAccentColor)
    private let info = NSButton()
    private let botAvatarButton = NSButton()
    private lazy var botConfig = chatButton(
        "gearshape", String(localized: "Settings"), target: self, action: #selector(openBotConfig))
    private lazy var audio = chatButton("phone", String(localized: "Audio call"), target: self, action: #selector(startAudio))
    private lazy var video = chatButton("video", String(localized: "Video call"), target: self, action: #selector(startVideo))
    private lazy var search = chatButton(
        "magnifyingglass", String(localized: "Search in chat"), target: self, action: #selector(find))
    private lazy var more = chatButton(
        "ellipsis", String(localized: "More chat actions"), target: self, action: #selector(showMore))

    var onCall: ((Bool) -> Void)?
    var onBotConfig: (() -> Void)? {
        didSet { updateBotConfigButtonVisibility() }
    }
    var onHeightChange: (() -> Void)?
    var makeMenu: (() -> NSMenu?)?
    var onFind: (() -> Void)?
    var onShowInfo: (() -> Void)? {
        didSet {
            info.isHidden = onShowInfo == nil
            botAvatarButton.isHidden = !isBotHeader || onShowInfo == nil
        }
    }

    private var peerStatus = ""
    private var activitySubtitle: String?
    private var activityIndicatorKind: ChatActivityIndicatorKind?
    private var isPeerOnline = false
    private var isOneToOneBotChat = false
    private var isContactRequest = false
    private var reserveLiveStatusWidth = false
    private(set) var isBotHeader = false
    private var accentColor: NSColor = .controlAccentColor
    private var lastDisplayedSubtitle = ""
    private var lastSubtitleWasAccent = false
    private var lastDisplayedIndicator: ChatActivityIndicatorKind?
    private var connectionLoop: ObservationLoop?

    var preferredHeight: CGFloat { isBotHeader ? Self.botHeight : Self.height }
    var titlePillWidth: CGFloat { titleGlass.frame.width }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = MacTypography.chatHeaderTitle
        subtitle.font = MacTypography.chatHeaderStatus
        subtitle.textColor = .secondaryLabelColor
        subtitle.wantsLayer = true
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        info.isBordered = false
        info.title = ""
        info.target = self
        info.action = #selector(showInfo)
        info.isHidden = true
        let infoLabel = String(localized: "Chat Info")
        info.toolTip = shortcutTip(infoLabel, "⌘I")
        search.toolTip = shortcutTip(String(localized: "Search in chat"), "⌘F")
        info.setAccessibilityLabel(infoLabel)

        botAvatarButton.isBordered = false
        botAvatarButton.title = ""
        botAvatarButton.target = self
        botAvatarButton.action = #selector(showInfo)
        botAvatarButton.isHidden = true
        botAvatarButton.toolTip = shortcutTip(infoLabel, "⌘I")
        botAvatarButton.setAccessibilityLabel(infoLabel)

        for glass in [titleGlass, actionsGlass] {
            glass.cornerRadius = Self.capsule / 2
            glass.contentView = FlippedView()
            addSubview(glass)
        }
        activityIndicator.isHidden = true
        for child in [avatar, title, activityIndicator, subtitle, info] { titleGlass.contentView?.addSubview(child) }
        addSubview(botAvatarButton)

        botConfig.isHidden = true
        audio.isHidden = true
        video.isHidden = true
        for button in [botConfig, audio, video, search, more] {
            button.symbolConfiguration = .init(pointSize: 15, weight: .medium)
            button.contentTintColor = .labelColor
            actionsGlass.contentView?.addSubview(button)
        }
        connectionLoop = ObservationLoop { [weak self] in self?.applyStatus(animated: true) }
    }

    isolated deinit { connectionLoop?.cancel() }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    func setAccent(_ color: NSColor) {
        accentColor = color
        avatar.setAccent(color)
        activityIndicator.indicatorColor = color
        if lastSubtitleWasAccent {
            subtitle.textColor = accentColor
        }
    }

    private func reservedLiveStatusWidth() -> CGFloat {
        guard reserveLiveStatusWidth, !isBotHeader else { return 0 }
        let font = subtitle.font ?? MacTypography.chatHeaderStatus
        let indicatorWidth = ChatActivityIndicatorView.indicatorSize.width
        var widest: CGFloat = 0
        for label in LivePresence.reserveLabels {
            let extra = label == LivePresence.onlineLabel ? 0 : indicatorWidth
            let w = ceil((label as NSString).size(withAttributes: [.font: font]).width) + extra
            widest = max(widest, w)
        }
        return widest
    }

    override func layout() {
        super.layout()
        let rtl = isRTL
        let inset = Self.inset, side = Self.capsule
        let buttons = [botConfig, audio, video, search, more].filter { !$0.isHidden }
        let actionsWidth = CGFloat(buttons.count) * side + 8
        let actionsRect = CGRect(x: bounds.width - inset - actionsWidth, y: inset, width: actionsWidth, height: side)
        actionsGlass.frame = flipFrameForRTL(actionsRect)
        for (index, button) in buttons.enumerated() {
            button.frame = flipFrameForRTL(
                CGRect(x: 4 + CGFloat(index) * side, y: 0, width: side, height: side), in: actionsWidth)
        }

        if isBotHeader {
            layoutCenteredBotHeader()
        } else {
            layoutStandardHeader(actionsRect: actionsRect, rtl: rtl)
        }
    }

    private func layoutStandardHeader(actionsRect: CGRect, rtl: Bool) {
        let inset = Self.inset, side = Self.capsule
        if avatar.superview !== titleGlass.contentView {
            avatar.removeFromSuperview()
            titleGlass.contentView?.addSubview(avatar, positioned: .below, relativeTo: info)
        }
        botAvatarButton.isHidden = true
        titleGlass.cornerRadius = side / 2

        // Avatar 32 with 4 around it, 8 to the text, 14 after it; the text gets at least 160 (or Live Status reserve).
        let titleW = ceil(title.cell?.cellSize.width ?? title.intrinsicContentSize.width) + 2
        let indicatorW: CGFloat = activityIndicator.isHidden ? 0 : ChatActivityIndicatorView.indicatorSize.width
        let subtitleW =
            subtitle.isHidden
            ? 0
            : ceil(subtitle.cell?.cellSize.width ?? subtitle.intrinsicContentSize.width) + 2 + indicatorW
        let text = max(160, max(max(titleW, subtitleW), reservedLiveStatusWidth()))
        let available = actionsRect.minX - 10 - inset
        let width = max(side, min(available, 4 + 32 + 8 + text + 14))
        titleGlass.frame = flipFrameForRTL(CGRect(x: inset, y: inset, width: width, height: side))
        avatar.frame = flipFrameForRTL(CGRect(x: 4, y: 4, width: 32, height: 32), in: width)
        let textWidth = max(0, width - 44 - 14)
        let titleHeight = ceil(title.intrinsicContentSize.height)
        let subtitleHeight = subtitle.isHidden ? 0 : ceil(subtitle.intrinsicContentSize.height)
        let top = floor((side - titleHeight - subtitleHeight) / 2)
        title.alignment = rtl ? .right : .left
        subtitle.alignment = rtl ? .right : .left
        title.frame = flipFrameForRTL(CGRect(x: 44, y: top, width: textWidth, height: titleHeight), in: width)
        if !activityIndicator.isHidden && !subtitle.isHidden {
            let indSize = ChatActivityIndicatorView.indicatorSize
            let indY = top + titleHeight + floor((subtitleHeight - indSize.height) / 2)
            activityIndicator.frame = flipFrameForRTL(
                CGRect(x: 44, y: indY, width: indSize.width, height: indSize.height), in: width)
            subtitle.frame = flipFrameForRTL(
                CGRect(
                    x: 44 + indSize.width, y: top + titleHeight,
                    width: max(0, textWidth - indSize.width), height: subtitleHeight),
                in: width)
        } else {
            subtitle.frame = flipFrameForRTL(
                CGRect(x: 44, y: top + titleHeight, width: textWidth, height: subtitleHeight), in: width)
        }
        info.frame = titleGlass.bounds
    }

    private func layoutCenteredBotHeader() {
        if avatar.superview !== self {
            avatar.removeFromSuperview()
            addSubview(avatar, positioned: .below, relativeTo: titleGlass)
        }
        botAvatarButton.isHidden = onShowInfo == nil

        let avatarSize = Self.botAvatarSize
        let avatarRect = CGRect(
            x: floor((bounds.width - avatarSize) / 2), y: 8, width: avatarSize, height: avatarSize)
        avatar.frame = avatarRect
        botAvatarButton.frame = avatarRect

        let compact = subtitle.isHidden
        let pillHeight: CGFloat = compact ? 32 : 44
        let horizontalPad: CGFloat = compact ? 16 : 18
        // The pill sits below `actionsGlass` (y=12..52), so it only needs pane-edge margin.
        let maxPillWidth = max(84, min(260, bounds.width - 2 * Self.inset))
        let titleW = ceil(title.cell?.cellSize.width ?? title.intrinsicContentSize.width) + 2
        let indicatorW: CGFloat = activityIndicator.isHidden ? 0 : ChatActivityIndicatorView.indicatorSize.width
        let subtitleTextW =
            subtitle.isHidden
            ? 0
            : ceil(subtitle.cell?.cellSize.width ?? subtitle.intrinsicContentSize.width) + 2
        let subtitleW = subtitleTextW + indicatorW
        let textW = max(titleW, subtitleW)
        let pillWidth = min(maxPillWidth, max(compact ? 84 : 120, textW + 2 * horizontalPad))
        let pillTop = avatarRect.maxY - 8
        titleGlass.cornerRadius = pillHeight / 2
        titleGlass.frame = CGRect(
            x: floor((bounds.width - pillWidth) / 2), y: pillTop, width: pillWidth, height: pillHeight)

        let innerWidth = max(0, pillWidth - 2 * horizontalPad)
        let titleHeight = ceil(title.intrinsicContentSize.height)
        let subtitleHeight = subtitle.isHidden ? 0 : ceil(subtitle.intrinsicContentSize.height)
        let top = floor((pillHeight - titleHeight - subtitleHeight) / 2) + (compact ? 1 : 0)
        title.alignment = .center
        subtitle.alignment = activityIndicator.isHidden ? .center : .left
        title.frame = CGRect(x: horizontalPad, y: top, width: innerWidth, height: titleHeight)
        if !activityIndicator.isHidden && !subtitle.isHidden {
            let indSize = ChatActivityIndicatorView.indicatorSize
            let clampedTextW = min(subtitleTextW, max(0, innerWidth - indSize.width))
            let totalW = indSize.width + clampedTextW
            let startX = horizontalPad + floor((innerWidth - totalW) / 2)
            let indY = top + titleHeight + floor((subtitleHeight - indSize.height) / 2)
            activityIndicator.frame = CGRect(x: startX, y: indY, width: indSize.width, height: indSize.height)
            subtitle.frame = CGRect(
                x: startX + indSize.width, y: top + titleHeight, width: clampedTextW, height: subtitleHeight)
        } else {
            subtitle.frame = CGRect(x: horizontalPad, y: top + titleHeight, width: innerWidth, height: subtitleHeight)
        }
        info.frame = titleGlass.bounds
    }

    @objc private func showMore() {
        makeMenu?()?.popUp(positioning: nil, at: NSPoint(x: more.bounds.minX, y: more.bounds.maxY), in: more)
    }

    func show(
        chat: ChatInfo?, peer: PeerContact?, item: ChatListItem?,
        botAvatar: BotAvatar? = nil, presence: PresenceStore.ActivePresence? = nil,
        isOnline: Bool = false,
        isOneToOneBotChat: Bool = false, hasNativeSupport: Bool = false,
        reserveLiveStatusWidth: Bool = false
    ) {
        self.isOneToOneBotChat = isOneToOneBotChat
        self.isContactRequest = chat?.isContactRequest ?? item?.isContactRequest ?? false
        self.reserveLiveStatusWidth = reserveLiveStatusWidth
        self.activitySubtitle = presence?.displayText
        self.activityIndicatorKind = presence.flatMap { ChatActivityIndicatorKind(presenceKind: $0.kind) }
        self.isPeerOnline = !isOneToOneBotChat && isOnline

        let hasAvatar = botAvatar != nil || chat?.profileImage != nil || item?.avatarPath != nil
        let nextBotHeader = isOneToOneBotChat && hasAvatar && (botAvatar != nil || hasNativeSupport)
        let headerStyleChanged = nextBotHeader != isBotHeader
        isBotHeader = nextBotHeader

        audio.isHidden = onCall == nil || !CallManager.canCall(chat, peer: peer)
        video.isHidden = audio.isHidden
        updateBotConfigButtonVisibility()

        title.stringValue = chat?.name ?? item?.name ?? ""
        peerStatus = isBotHeader ? "" : (chat.flatMap { PeerStatus.subtitle(chat: $0, peer: peer) } ?? "")
        avatar.configure(
            chat: chat, item: item, avatar: botAvatar,
            presence: isBotHeader ? presence : nil, elevated: isBotHeader)
        applyStatus(animated: !headerStyleChanged)
        if headerStyleChanged {
            onHeightChange?()
        }
        needsLayout = true
    }

    private func updateBotConfigButtonVisibility() {
        botConfig.isHidden = !(isOneToOneBotChat && !isContactRequest && onBotConfig != nil)
        needsLayout = true
    }

    /// Priority: Offline > Connection status > Live activity (accent color) > Online (accent color) > Peer status.
    private func applyStatus(animated: Bool = false) {
        let nextText: String
        let nextIndicator: ChatActivityIndicatorKind?
        let isAccent: Bool
        if SyncPause.shared.isOn {
            nextText = String(localized: "Offline")
            nextIndicator = nil
            isAccent = false
        } else if let connection = ConnectionStatus.shared.connection?.text {
            nextText = connection
            nextIndicator = nil
            isAccent = false
        } else if let activity = activitySubtitle, !activity.isEmpty {
            nextText = activity
            nextIndicator = activityIndicatorKind
            isAccent = true
        } else if isPeerOnline {
            nextText = LivePresence.onlineLabel
            nextIndicator = nil
            isAccent = true
        } else {
            nextText = peerStatus
            nextIndicator = nil
            isAccent = false
        }

        let changed =
            nextText != lastDisplayedSubtitle || isAccent != lastSubtitleWasAccent
            || nextIndicator != lastDisplayedIndicator
        lastDisplayedSubtitle = nextText
        lastSubtitleWasAccent = isAccent
        lastDisplayedIndicator = nextIndicator

        if animated, changed, window?.isVisible == true, !PowerSaving.reducesMotion {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.2
            subtitle.layer?.add(transition, forKey: "subtitleCrossfade")
        }

        subtitle.stringValue = nextText
        subtitle.textColor = isAccent ? accentColor : .secondaryLabelColor
        subtitle.isHidden = nextText.isEmpty
        if let nextIndicator, !nextText.isEmpty {
            activityIndicator.kind = nextIndicator
            activityIndicator.indicatorColor = isAccent ? accentColor : .secondaryLabelColor
            activityIndicator.isHidden = false
        } else {
            activityIndicator.isHidden = true
        }
        needsLayout = true
    }

    @objc private func openBotConfig() { onBotConfig?() }
    @objc private func startAudio() { onCall?(false) }
    @objc private func startVideo() { onCall?(true) }
    @objc private func find() { onFind?() }
    @objc private func showInfo() { onShowInfo?() }
}

/// Top-left origin, for frame layout inside glass and other containers.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
