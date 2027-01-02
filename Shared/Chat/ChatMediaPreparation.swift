import Chatmail
import Foundation

extension ChatStore {
    /// Decodes what the rows' first frame needs (thumbnails, voice duration and waveform), so a row never appears
    /// with a placeholder that fills in a moment later. Cached entries return at once, so a warm reload costs nothing.
    /// Link previews come from the network and can't be waited for; they only start loading here.
    static func prepareMedia(
        _ messages: some Sequence<ChatMessage>, accountId: Int? = nil,
        isOneToOneBotChat: Bool = false, trustedBotSenderId: Int? = nil,
        suppressesLinkPreviews: Bool = false, client: (any CoreClient)? = nil
    ) async {
        var links: [URL] = []
        var nativeBotChatIds: Set<Int> = []
        let cleans = UserDefaults.standard.bool(forKey: PastedLinkCleaner.receivedKey)
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            // Decode newest first so visible rows finish before a preload timeout.
            for message in messages.reversed() {
                // A single emoji drawn as a sticker warms like one, so it never shows the skeleton first.
                let emojiSticker =
                    message.file == nil && BubbleContentKind(message) == .emoji
                    ? StickerLibrary.shared.animatedEmojiPath(for: message.text) : nil
                guard let file = message.file ?? emojiSticker, message.downloadState ?? "Done" == "Done" else {
                    // Only plain text rows get a card; a picture still downloading doesn't.
                    if !suppressesLinkPreviews, LinkPreviewStore.isEnabled, message.viewType == "Text", !message.text.isEmpty,
                        let url = MessageLinks.firstWebURL(
                            in: PastedLinkCleaner.cleanedReceived(message, enabled: cleans) ?? message.text),
                        !LinkPreviewStore.isWarm(url)
                    {
                        links.append(url)
                        if running == 4 {
                            await group.next()
                            running -= 1
                        }
                        group.addTask { await LinkPreviewStore.warmFromDisk(url) }
                        running += 1
                    }
                    continue
                }
                // At most four decodes at once.
                if running == 4 {
                    await group.next()
                    running -= 1
                }
                switch BubbleContentKind(message) {
                case .sticker where message.isLottieSticker, .emoji:
                    if LottieSticker.cached(file) == nil || LottieSticker.posterFrame(file) == nil {
                        group.addTask { await LottieSticker.prepareForChat(file) }
                        running += 1
                    }
                case .media, .sticker:
                    let isVideo = message.viewType == "Video"
                    if message.isSpoiler {
                        if SpoilerCoverCache.cached(file) == nil {
                            group.addTask { _ = await SpoilerCoverCache.load(file, isVideo: isVideo) }
                            running += 1
                        }
                    } else if BubbleImageCache.cached(file) == nil {
                        group.addTask { _ = await BubbleImageCache.load(file, isVideo: isVideo) }
                        running += 1
                    }
                case .voice:
                    let url = URL(fileURLWithPath: file)
                    if VoiceWaveforms.cached(url) == nil {
                        group.addTask { _ = try? await VoiceWaveforms.shared.envelope(url) }
                        running += 1
                    }
                case .file where message.viewType == "Webxdc" && StickerPackInstall.isPack(message.fileName):
                    if let accountId,
                        StickerPackInstall.shared.state(accountId: accountId, messageId: message.id) == nil
                    {
                        group.addTask {
                            await StickerPackInstall.shared.load(
                                accountId: accountId, chatId: message.chatId, messageId: message.id,
                                file: file, library: .shared)
                        }
                        running += 1
                    }
                case .file
                where message.viewType == "Webxdc" && !message.isOutgoing && isOneToOneBotChat
                    && (trustedBotSenderId == nil || message.fromId == trustedBotSenderId):
                    if let accountId {
                        let resolution = WebxdcNativeStore.shared.resolution(accountId: accountId, messageId: message.id)
                        let info = WebxdcStore.shared.info(accountId: accountId, messageId: message.id)
                        let needsPollLoad =
                            resolution == .unsupported
                            && (info == nil
                                || (PollSchema.isDiguesPoll(info)
                                    && PollStore.shared.state(accountId: accountId, messageId: message.id) == nil))
                        let needsNativeLoad =
                            resolution == nil
                            || (resolution == .supported(.askV1)
                                && AskStore.shared.state(accountId: accountId, messageId: message.id)?.snapshot == nil)
                            || (resolution == .supported(.botAvatarV1)
                                && BotAvatarStore.shared.shouldIngest(
                                    accountId: accountId, chatId: message.chatId, messageId: message.id))
                            || (resolution == .supported(.botConfigV1)
                                && BotConfigStore.shared.state(accountId: accountId, messageId: message.id) == nil)
                            || (resolution == .supported(.assistantTaskV1)
                                && AssistantTaskStore.shared.state(accountId: accountId, messageId: message.id)?.snapshot
                                    == nil)
                            || (resolution == .supported(.secretV1)
                                && SecretStore.shared.state(accountId: accountId, messageId: message.id)?.snapshot
                                    == nil)
                            || (resolution == .supported(.formV1)
                                && FormStore.shared.state(accountId: accountId, messageId: message.id)?.snapshot
                                    == nil)
                            || needsPollLoad
                        if needsNativeLoad {
                            group.addTask {
                                let nativeType = await WebxdcNativeStore.shared.load(
                                    accountId: accountId, messageId: message.id, file: file)
                                if let nativeType {
                                    await PresenceStore.shared.markNativeSupported(
                                        accountId: accountId, chatId: message.chatId)
                                    if nativeType != .presenceV1 {
                                        await MainActor.run {
                                            BotProfileIndex.shared.markBotChat(
                                                accountId: accountId, chatId: message.chatId)
                                            BotRuntimeRegistry.shared.ensureRuntime(
                                                accountId: accountId, client: client)
                                        }
                                    }
                                }
                                if nativeType == .askV1 {
                                    await AskStore.shared.load(
                                        accountId: accountId, messageId: message.id, client: client)
                                } else if nativeType == .botAvatarV1 {
                                    await BotAvatarStore.shared.ingest(
                                        accountId: accountId, chatId: message.chatId, messageId: message.id,
                                        file: file, isOutgoing: false, isOneToOne: true, isPeerBot: true)
                                } else if nativeType == .botConfigV1 {
                                    await BotConfigStore.shared.load(
                                        accountId: accountId, chatId: message.chatId, messageId: message.id,
                                        client: client)
                                } else if nativeType == .assistantTaskV1 {
                                    await AssistantTaskStore.shared.load(
                                        accountId: accountId, chatId: message.chatId, messageId: message.id,
                                        client: client)
                                } else if nativeType == .secretV1 {
                                    await SecretStore.shared.load(
                                        accountId: accountId, messageId: message.id, client: client)
                                } else if nativeType == .formV1 {
                                    await FormStore.shared.load(
                                        accountId: accountId, messageId: message.id, client: client)
                                } else if case .htmlV1 = nativeType {
                                    await WebxdcStore.shared.load(
                                        accountId: accountId, messageId: message.id, client: client)
                                } else if nativeType == nil {
                                    await Self.prepareGenericWebxdcAndPoll(
                                        accountId: accountId, messageId: message.id, client: client)
                                }
                            }
                            running += 1
                        }
                        nativeBotChatIds.insert(message.chatId)
                    }
                case .file where message.viewType == "Webxdc":
                    if let accountId {
                        let needsNative =
                            WebxdcNativeStore.shared.resolution(accountId: accountId, messageId: message.id) == nil
                        let info = WebxdcStore.shared.info(accountId: accountId, messageId: message.id)
                        let needsWebxdc =
                            info == nil
                            || (PollSchema.isDiguesPoll(info)
                                && PollStore.shared.state(accountId: accountId, messageId: message.id) == nil)
                        if needsNative || needsWebxdc {
                            group.addTask {
                                if needsNative {
                                    _ = await WebxdcNativeStore.shared.load(
                                        accountId: accountId, messageId: message.id, file: file)
                                }
                                if needsWebxdc {
                                    await Self.prepareGenericWebxdcAndPoll(
                                        accountId: accountId, messageId: message.id, client: client)
                                }
                            }
                            running += 1
                        }
                    }
                case .text, .file, .call, .location:
                    break
                }
            }
        }
        let discoveredNativeBot =
            isOneToOneBotChat
            && accountId.map { id in
                nativeBotChatIds.contains { PresenceStore.shared.hasNativeSupport(accountId: id, chatId: $0) }
            } == true
        guard !suppressesLinkPreviews, !discoveredNativeBot, !links.isEmpty, PowerSaving.shared.allows(.preloadMedia) else {
            return
        }
        // One at a time, newest first; the caller doesn't wait for the network.
        Task { [links] in
            // Turning received previews off stops the queue even while sending ones keep fetching allowed.
            for url in links.reversed() where LinkPreviewStore.isEnabled { _ = await LinkPreviewStore.load(url) }
        }
    }

    private static func prepareGenericWebxdcAndPoll(accountId: Int, messageId: Int, client: (any CoreClient)?) async {
        if WebxdcStore.shared.info(accountId: accountId, messageId: messageId) == nil {
            await WebxdcStore.shared.load(accountId: accountId, messageId: messageId, client: client)
        }
        if PollSchema.isDiguesPoll(WebxdcStore.shared.info(accountId: accountId, messageId: messageId)),
            PollStore.shared.state(accountId: accountId, messageId: messageId) == nil
        {
            await PollStore.shared.load(accountId: accountId, messageId: messageId, client: client)
        }
    }
}
