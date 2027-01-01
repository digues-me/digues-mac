import AppKit
import Chatmail
import ImageIO

struct WebxdcBubble: Equatable {
    enum NativeCard: Equatable {
        case ask(AskReducedState)
        case botConfig(BotConfigReducedState)
        case secret(SecretReducedState)
        case form(FormReducedState)
        case assistantTask(AssistantTaskReducedState, isStopPending: Bool)
        case html(aspectRatio: Double)
        case silent(WebxdcNativeType)
    }

    let key: WebxdcStore.Key
    let info: WebxdcInfo?
    let icon: CGImage?
    /// A `.stickers.xdc`: the bubble names its stickers and opens its preview instead of the app.
    let isPack: Bool
    /// The pack's check, nil until it is done.
    let pack: StickerPackInstall.State?
    /// The pack's animated cover is parsed and cached, so it plays where the icon would be.
    let hasCover: Bool
    let nativeType: WebxdcNativeType?
    let nativeCard: NativeCard?
    let askDraft: AskDraft?
    let askError: String?
    let secretError: String?
    let askExpandedDetails: Set<String>
    let askResolvedExpanded: Bool
    let canSend: Bool
    let isOneToOneBotChat: Bool
    let botIdentity: BotConfigCardView.BotIdentity?

    nonisolated static func nativeTrustContext(
        isOutgoing: Bool, isOneToOneChat: Bool, isPeerBot: Bool, isAcceptedChat: Bool = true
    ) -> WebxdcNativeTrust.Context {
        WebxdcNativeTrust.Context(
            isOutgoing: isOutgoing, isOneToOneChat: isOneToOneChat, isPeerBot: isPeerBot,
            isAcceptedChat: isAcceptedChat)
    }

    @MainActor init(
        accountId: Int,
        messageId: Int,
        isOutgoing: Bool = false,
        isOneToOneChat: Bool = false,
        isPeerBot: Bool = false,
        isAcceptedChat: Bool = true,
        isPack: Bool = false,
        ready: Bool = true,
        canSend: Bool = true,
        botIdentity: BotConfigCardView.BotIdentity? = nil,
        askStore: AskStore = .shared
    ) {
        key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        info = WebxdcStore.shared.info(accountId: accountId, messageId: messageId)
        icon = WebxdcStore.shared.icon(accountId: accountId, messageId: messageId)
        self.isPack = isPack
        self.canSend = canSend
        self.isOneToOneBotChat = isOneToOneChat && isPeerBot
        pack = isPack ? StickerPackInstall.shared.state(accountId: accountId, messageId: messageId) : nil
        hasCover =
            pack?.pack?.cover != nil
            && LottieSticker.cached(StickerPackInstall.coverKey(accountId: accountId, messageId: messageId)) != nil
        self.botIdentity = botIdentity
        nativeType = WebxdcNativeStore.shared.nativeType(accountId: accountId, messageId: messageId)

        let trust = Self.nativeTrustContext(
            isOutgoing: isOutgoing, isOneToOneChat: isOneToOneChat, isPeerBot: isPeerBot,
            isAcceptedChat: isAcceptedChat)
        if !isPack, ready, let type = nativeType, WebxdcNativeTrust.allows(type, in: trust) {
            switch type {
            case .askV1:
                if let reduced = askStore.state(accountId: accountId, messageId: messageId),
                    let snapshot = reduced.snapshot
                {
                    nativeCard = .ask(reduced)
                    askDraft = askStore.draft(accountId: accountId, messageId: messageId, seq: snapshot.seq)
                    askError = askStore.errorMessage(accountId: accountId, messageId: messageId)
                    secretError = nil
                    askExpandedDetails = askStore.expandedDetailKeys(accountId: accountId, messageId: messageId)
                    askResolvedExpanded = askStore.isResolvedCardExpanded(accountId: accountId, messageId: messageId)
                } else {
                    nativeCard = nil
                    askDraft = nil
                    askError = nil
                    secretError = nil
                    askExpandedDetails = []
                    askResolvedExpanded = false
                }
            case .secretV1:
                if let reduced = SecretStore.shared.state(accountId: accountId, messageId: messageId),
                    reduced.snapshot != nil
                {
                    nativeCard = .secret(reduced)
                    secretError = SecretStore.shared.errorMessage(accountId: accountId, messageId: messageId)
                } else {
                    nativeCard = nil
                    secretError = nil
                }
                askDraft = nil
                askError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            case .formV1:
                if let reduced = FormStore.shared.state(accountId: accountId, messageId: messageId),
                    reduced.snapshot != nil
                {
                    nativeCard = .form(reduced)
                } else {
                    nativeCard = nil
                }
                askDraft = nil
                askError = nil
                secretError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            case .assistantTaskV1:
                if let reduced = AssistantTaskStore.shared.state(accountId: accountId, messageId: messageId),
                    reduced.snapshot != nil
                {
                    let stopPending = AssistantTaskStore.shared.isStopPending(
                        accountId: accountId, messageId: messageId)
                    nativeCard = .assistantTask(reduced, isStopPending: stopPending)
                } else {
                    nativeCard = nil
                }
                askDraft = nil
                askError = nil
                secretError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            case .htmlV1(let aspectRatio):
                nativeCard = .html(aspectRatio: aspectRatio)
                askDraft = nil
                askError = nil
                secretError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            case .botConfigV1:
                if let reduced = BotConfigStore.shared.state(accountId: accountId, messageId: messageId),
                    reduced.snapshot != nil
                {
                    nativeCard = .botConfig(reduced)
                } else {
                    nativeCard = .silent(type)
                }
                askDraft = nil
                askError = nil
                secretError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            case .presenceV1, .botAvatarV1:
                nativeCard = .silent(type)
                askDraft = nil
                askError = nil
                secretError = nil
                askExpandedDetails = []
                askResolvedExpanded = false
            }
        } else {
            nativeCard = nil
            askDraft = nil
            askError = nil
            secretError = nil
            askExpandedDetails = []
            askResolvedExpanded = false
        }
    }

    static func fallbackTitle(_ message: ChatMessage) -> String {
        let title = ((message.fileName ?? "") as NSString).deletingPathExtension
        return title.isEmpty ? String(localized: "App") : title
    }
}

extension ChatRowLayout {
    mutating func addWebxdc(
        _ app: WebxdcBubble?, message: ChatMessage, at origin: CGPoint, width: CGFloat,
        style: ChatRowStyle, ready: Bool
    ) -> CGRect {
        let isPack = app?.isPack == true
        webxdcKey = ready ? app?.key : nil
        if ready, !isPack, let file = message.file {
            webxdcNativeLoad = (message.chatId, file, !message.isOutgoing && app?.isOneToOneBotChat == true)
        }
        if let app, case .ask(let state) = app.nativeCard, let snapshot = state.snapshot,
            let measured = AskCardView.measure(
                accountId: app.key.accountId,
                messageId: app.key.messageId,
                state: state,
                draft: app.askDraft ?? AskDraft(seq: snapshot.seq),
                errorText: app.askError,
                expandedDetails: app.askExpandedDetails,
                isResolvedExpanded: app.askResolvedExpanded,
                canSend: app.canSend,
                isOutgoing: isOutgoing,
                at: origin,
                maxWidth: width,
                style: style
            )
        {
            askCard = measured
            askStatusText = measured.statusText
            return measured.rect
        }
        if let app, case .secret(let state) = app.nativeCard,
            let measured = SecretCardView.measure(
                accountId: app.key.accountId,
                messageId: app.key.messageId,
                state: state,
                errorText: app.secretError,
                canSend: app.canSend,
                isOutgoing: isOutgoing,
                at: origin,
                maxWidth: width,
                style: style
            )
        {
            secretCard = measured
            return measured.rect
        }
        if let app, case .form(let state) = app.nativeCard,
            let measured = FormCardView.measure(
                accountId: app.key.accountId,
                messageId: app.key.messageId,
                state: state,
                canSend: app.canSend,
                isOutgoing: isOutgoing,
                at: origin,
                maxWidth: width,
                style: style
            )
        {
            formCard = measured
            return measured.rect
        }
        if let app, case .assistantTask(let state, let isStopPending) = app.nativeCard,
            let measured = AssistantTaskCardView.measure(
                accountId: app.key.accountId,
                chatId: message.chatId,
                messageId: app.key.messageId,
                state: state,
                isStopPending: isStopPending,
                canSend: app.canSend,
                at: CGPoint(x: 0, y: origin.y),
                maxWidth: width,
                style: style
            )
        {
            assistantTaskCard = measured
            return measured.rect
        }
        if let app, case .html(let aspectRatio) = app.nativeCard, let file = message.file {
            let title = app.info?.name ?? WebxdcBubble.fallbackTitle(message)
            let measured = HtmlCardView.measure(
                accountId: app.key.accountId,
                messageId: app.key.messageId,
                file: file,
                aspectRatio: aspectRatio,
                title: title,
                at: origin,
                maxWidth: width,
                style: style
            )
            htmlCard = measured
            return measured.rect
        }
        if ready, case .botConfig(let reduced) = app?.nativeCard, let snapshot = reduced.snapshot,
            let identity = app?.botIdentity
        {
            let size = BotConfigCardView.size(for: snapshot, maxWidth: width)
            let rect = CGRect(origin: origin, size: size)
            botConfigCard = BotConfigCardView.Style(
                rect: rect,
                identity: identity,
                title: snapshot.title,
                notice: snapshot.notice,
                isClosed: snapshot.state == .closed,
                ink: style.incomingText,
                secondary: style.incomingMeta,
                accent: style.accent,
                dark: style.isDark
            )
            return rect
        }

        let width = min(width, 232)
        let side = min(44, width)
        let icon = CGRect(origin: origin, size: CGSize(width: side, height: side))
        if isPack, ready, let file = message.file { stickerPackFile = (message.chatId, file) }
        if isPack, app?.hasCover == true, let key = app?.key {
            packCover = (icon, StickerPackInstall.coverKey(accountId: key.accountId, messageId: key.messageId))
        } else {
            webxdcIcon = (icon, app?.icon)
        }
        let ink = isOutgoing ? style.outgoingText : style.incomingText
        let detail = isOutgoing ? style.outgoingMeta : style.incomingMeta
        let accent = isOutgoing ? style.outgoingAccent : style.accent
        // A pack shows its app name, which names the part of a split pack ("Animated Emoji 2 of 4").
        let name =
            isPack
            ? app?.info?.name ?? String((message.fileName ?? "").dropLast(".stickers.xdc".count))
            : app?.info?.name ?? WebxdcBubble.fallbackTitle(message)
        if app?.icon == nil, packCover == nil {
            panels.append((icon, accent.withAlphaComponent(0.14), 10))
            let initial = line(String(name.prefix(1)).uppercased(), MacTypography.avatarInitials, accent, side)
            parts.append(.init(layout: initial, origin: centered(initial, in: icon)))
        }
        let left = icon.maxX + 10
        let labelWidth = max(1, width - side - 10)
        let title = line(name, MacTypography.header, ink, labelWidth)
        let summaryText: String
        if isPack {
            summaryText =
                app?.pack?.pack.map { String(localized: "\($0.stickers.count) Stickers") }
                ?? String(localized: "Sticker Pack")
        } else if app?.nativeType == .presenceV1 {
            summaryText = String(localized: "Live status channel")
        } else if app?.nativeType == .botAvatarV1 {
            summaryText = String(localized: "Animated avatar")
        } else if app?.nativeType == .botConfigV1 {
            summaryText = String(localized: "Settings")
        } else if app?.nativeType == .secretV1 {
            summaryText = String(localized: "Secret request")
        } else if app?.nativeType == .formV1 {
            summaryText = String(localized: "Form")
        } else if app?.nativeType == .assistantTaskV1 {
            summaryText = String(localized: "Working…")
        } else {
            summaryText = app?.info?.summary.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "App")
        }
        let summary = line(summaryText, MacTypography.body, detail, labelWidth)
        let top = floor(icon.midY - (title.size.height + 2 + summary.size.height) / 2)
        parts.append(.init(layout: title, origin: CGPoint(x: left, y: top)))
        parts.append(.init(layout: summary, origin: CGPoint(x: left, y: top + title.size.height + 2)))
        let button = CGRect(x: origin.x, y: icon.maxY + 8, width: width, height: 28)
        let downloading = message.downloadState == "InProgress"
        let label =
            downloading
            ? String(localized: "Downloading…")
            : !ready ? String(localized: "Download") : isPack ? Self.packButton(app?.pack) : String(localized: "Start")
        webxdcButton = label
        let action = line(label, MacTypography.chatHeaderTitle, accent, width)
        panels.append((button, accent.withAlphaComponent(0.15), button.height / 2))
        parts.append(.init(layout: action, origin: centered(action, in: button)))
        let box = icon.union(button)
        if !downloading { targets.append(Target(rect: box, action: ready ? .webxdc : .download)) }
        return box
    }

    private static func packButton(_ state: StickerPackInstall.State?) -> String {
        switch state {
        case .added: String(localized: "Added")
        case .update: String(localized: "Update")
        case .adding: String(localized: "Adding…")
        case .updating: String(localized: "Updating…")
        case .ready, .addFailed, .failed, nil: String(localized: "Open")
        }
    }

    private func line(_ value: String, _ font: NSFont, _ color: NSColor, _ width: CGFloat) -> ChatTextLayout {
        ChatTextLayout(
            NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color]),
            width: width, truncated: true)
    }

    private func centered(_ line: ChatTextLayout, in box: CGRect) -> CGPoint {
        CGPoint(x: floor(box.midX - line.size.width / 2), y: floor(box.midY - line.size.height / 2))
    }
}

extension WebxdcStore {
    @concurrent static func decodeIcon(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 240,
            ] as CFDictionary)
    }
}
