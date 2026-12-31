import AVFoundation
import Chatmail
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How a media message is concealed on the wire and in the UI.
enum MediaConcealment: Equatable, Hashable, Sendable {
    /// Normal visible photo, GIF or video.
    case none
    /// Tap to reveal inline with particle dust; no Face ID or auto-delete (`SPOILER_` prefix).
    case spoiler
    /// Requires Face ID + View Once alert, opens in a single-item viewer, and deletes locally on close (`VIEWONCE_` prefix).
    case viewOnce

    nonisolated var isHidden: Bool { self != .none }
}

extension ChatMessage {
    /// Concealment mode inferred from the message's viewType and filename prefix.
    nonisolated var mediaConcealment: MediaConcealment {
        MediaSpoiler.concealment(viewType: viewType, fileName: fileName)
    }

    /// True for any hidden media (either Spoiler or View Once).
    nonisolated var isSpoiler: Bool { mediaConcealment.isHidden }

    /// True only for View Once media (`VIEWONCE_` prefix).
    nonisolated var isViewOnce: Bool { mediaConcealment == .viewOnce }
}

/// Wire convention and send preparation for hidden media (Spoiler and View Once: images, GIFs and videos).
/// Core replaces the filename when viewtype is Image/Gif/Video, so hidden media is submitted as `"File"` with a
/// `SPOILER_` or `VIEWONCE_` filename; core infers the media type from the file bytes and keeps the filename intact.
enum MediaSpoiler {
    nonisolated static let spoilerPrefix = "SPOILER_"
    nonisolated static let viewOncePrefix = "VIEWONCE_"
    /// Reaction sent by a Digues recipient when closing a View Once item so the sender's device can delete it too.
    nonisolated static let viewedReaction = "👁️"
    nonisolated static let supportedViewTypes: Set<String> = ["Image", "Gif", "Video"]

    nonisolated static func concealment(viewType: String, fileName: String?) -> MediaConcealment {
        guard supportedViewTypes.contains(viewType), let fileName else { return .none }
        if fileName.hasPrefix(viewOncePrefix) { return .viewOnce }
        if fileName.hasPrefix(spoilerPrefix) { return .spoiler }
        return .none
    }

    nonisolated static func isSpoiler(viewType: String, fileName: String?) -> Bool {
        concealment(viewType: viewType, fileName: fileName).isHidden
    }

    /// Outgoing View Once media outside Saved Messages is locked on the sender's device so it cannot be reopened.
    nonisolated static func isLockedOutgoing(_ message: ChatMessage, isSelfTalk: Bool) -> Bool {
        message.isViewOnce && message.isOutgoing && !isSelfTalk
    }

    /// Number of contacts other than self who acknowledged viewing this message with `viewedReaction`.
    nonisolated static func otherViewerCount(in message: ChatMessage) -> Int {
        guard let reaction = message.reactions?.reactions.first(where: { $0.emoji == viewedReaction }) else {
            return 0
        }
        return max(0, reaction.count - (reaction.isFromSelf ? 1 : 0))
    }

    nonisolated static func wireViewtype(for item: OutgoingAttachment) -> String {
        item.concealment.isHidden && supportedViewTypes.contains(item.viewtype) ? "File" : item.viewtype
    }

    /// Fixed wire name so library filenames never leak and forwarding can never double-prefix.
    nonisolated static func wireFilename(
        for viewtype: String, sourceFilename: String, concealment: MediaConcealment = .spoiler, recodedToJPEG: Bool = false
    ) -> String {
        let prefix: String
        switch concealment {
        case .none: return sourceFilename
        case .spoiler: prefix = spoilerPrefix
        case .viewOnce: prefix = viewOncePrefix
        }
        switch viewtype {
        case "Gif":
            return "\(prefix)animation.gif"
        case "Video":
            return "\(prefix)video.mp4"
        case "Image":
            let ext = URL(fileURLWithPath: sourceFilename).pathExtension.lowercased()
            return !recodedToJPEG && ext == "png" ? "\(prefix)image.png" : "\(prefix)image.jpg"
        default:
            return sourceFilename
        }
    }

    /// Core's `media_quality` limits: 0 balanced (940 KB / 1760 px), 1 worse (130 KB / 640 px).
    nonisolated static func limits(for mediaQuality: Int) -> (maxBytes: Int, maxGeoMean: Double) {
        mediaQuality == 1 ? (130_000, 640) : (940_000, 1760)
    }

    /// Downscales a hidden image sent through the `"File"` route when it exceeds core's byte limit,
    /// because core skips its own image recoding for `"File"`. Returns nil when no resize is needed.
    @concurrent static func prepareForSend(of url: URL, viewtype: String, mediaQuality: Int) async throws -> URL? {
        guard viewtype == "Image" else { return nil }
        let limit = limits(for: mediaQuality)
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize > limit.maxBytes else { return nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = props[kCGImagePropertyPixelWidth] as? Double,
            let height = props[kCGImagePropertyPixelHeight] as? Double,
            width > 0, height > 0
        else { return nil }
        let geoMean = (width * height).squareRoot()
        let scale = min(1.0, limit.maxGeoMean / geoMean)
        let maxPixel = max(1, Int((max(width, height) * scale).rounded()))
        guard let scaled = ImageThumbnail.cgImage(from: source, maxPixelSize: maxPixel) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "clean/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appending(path: "hidden_image.jpg")
        do {
            guard let destination = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(
                destination, scaled,
                [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            return target
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

/// Pre-rendered opaque blurred covers for hidden media, cached separately from `BubbleImageCache`.
enum SpoilerCoverCache {
    private static let maxPixelSize: CGFloat = 64
    private static let blurSigma: CGFloat = 6

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private final class Box {
        let image: ChatThumbnailImage
        init(_ image: ChatThumbnailImage) { self.image = image }
    }
    private nonisolated static let ciContext = CIContext(options: [.cacheIntermediates: false])

    static func cached(_ path: String) -> ChatThumbnailImage? {
        cache.object(forKey: path as NSString)?.image
    }

    static func remove(_ path: String) {
        cache.removeObject(forKey: path as NSString)
    }

    @concurrent static func load(_ path: String, isVideo: Bool) async -> ChatThumbnailImage? {
        if let hit = cached(path) { return hit }
        let raw: CGImage?
        if isVideo {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            raw = try? await generator.image(at: .zero).image
        } else {
            raw = thumbnail(path)
        }
        guard let raw, let blurred = blur(raw) else { return nil }
        let wrapped = BubbleImageCache.wrap(blurred, for: path)
        cache.setObject(Box(wrapped), forKey: path as NSString, cost: blurred.bytesPerRow * blurred.height)
        return wrapped
    }

    /// Downscales to at most 64 px if needed, clamps edges so corners stay opaque, and applies a sigma-6 Gaussian blur.
    nonisolated static func blur(_ cgImage: CGImage) -> CGImage? {
        var input = CIImage(cgImage: cgImage)
        let longest = max(input.extent.width, input.extent.height)
        if longest > maxPixelSize, longest > 0 {
            let scale = maxPixelSize / longest
            input = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let extent = input.extent.integral
        guard !extent.isEmpty else { return nil }
        let blurred =
            input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: extent)
        return ciContext.createCGImage(blurred, from: extent)
    }

    private static func thumbnail(_ path: String) -> CGImage? {
        ImageThumbnail.cgImage(path: path, maxPixelSize: Int(maxPixelSize))
    }
}

/// Coordinates View Once deletion across both sides of a chat:
/// 1. Tracks active View Once viewers and persists pending local consumption so crashes/dismissals never leave items stuck.
/// 2. Sends `MediaSpoiler.viewedReaction` before deleting locally when closing an incoming View Once item.
/// 3. Persists pending outgoing View Once IDs (with group recipient snapshots) and sweeps them on launch, activation,
///    `.overflow`, `.reactionsChanged`, and chat load — deleting for all once viewed (1:1 or every group recipient by ID),
///    or deleting locally only after `maxSenderLifetime` (24 h) when no signal arrives.
@MainActor final class ViewOnceReaper {
    static let shared = ViewOnceReaper()

    struct PendingOutgoing: Codable, Equatable, Sendable {
        let accountId: Int
        let messageId: Int
        /// Non-self member IDs snapshotted when sent in a group chat so later membership changes never delete unopened copies.
        let recipientIds: [Int]?
    }

    struct PendingIncoming: Codable, Equatable, Sendable {
        let accountId: Int
        let messageId: Int
    }

    private static let pendingOutgoingKey = "viewOncePendingOutgoing"
    private static let pendingIncomingKey = "viewOncePendingIncoming"
    static let defaultMaxSenderLifetime: TimeInterval = 24 * 60 * 60

    private let defaults: UserDefaults
    private let maxSenderLifetime: TimeInterval
    private let now: () -> Date
    private var client: (any CoreClient)?
    private var pendingOutgoing: [String: PendingOutgoing]
    private var pendingIncoming: [String: PendingIncoming]
    private var activeViewerKeys: Set<String> = []
    private var inFlightDeletes: Set<String> = []
    private var sweepTask: Task<Void, Never>?
    private var sweepPending = false
    private var sweepPendingAccountId: Int?

    init(
        defaults: UserDefaults = .standard,
        maxSenderLifetime: TimeInterval = ViewOnceReaper.defaultMaxSenderLifetime,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.maxSenderLifetime = maxSenderLifetime
        self.now = now
        self.pendingOutgoing = Self.loadMap(from: defaults, key: Self.pendingOutgoingKey)
        self.pendingIncoming = Self.loadMap(from: defaults, key: Self.pendingIncomingKey)
    }

    func attach(_ client: any CoreClient) {
        self.client = client
    }

    func trackOutgoing(accountId: Int, messageId: Int, recipientIds: [Int]?) {
        guard messageId > 0 else { return }
        let key = storageKey(accountId: accountId, messageId: messageId)
        let entry = PendingOutgoing(accountId: accountId, messageId: messageId, recipientIds: recipientIds)
        guard pendingOutgoing[key] != entry else { return }
        // Preserve an existing recipient snapshot if one was captured at send time.
        if let existing = pendingOutgoing[key], existing.recipientIds != nil, recipientIds == nil { return }
        pendingOutgoing[key] = entry
        persistOutgoing()
    }

    func forgetOutgoing(accountId: Int, messageIds: [Int]) {
        var changed = false
        for messageId in messageIds where messageId > 0 {
            let key = storageKey(accountId: accountId, messageId: messageId)
            if pendingOutgoing.removeValue(forKey: key) != nil { changed = true }
        }
        if changed { persistOutgoing() }
    }

    func clearAccount(accountId: Int) {
        let beforeOut = pendingOutgoing.count
        pendingOutgoing = pendingOutgoing.filter { $0.value.accountId != accountId }
        if pendingOutgoing.count != beforeOut { persistOutgoing() }
        let beforeIn = pendingIncoming.count
        pendingIncoming = pendingIncoming.filter { $0.value.accountId != accountId }
        if pendingIncoming.count != beforeIn { persistIncoming() }
    }

    private func hasPendingOutgoing(for accountId: Int) -> Bool {
        if accountId == 0 { return !pendingOutgoing.isEmpty }
        return pendingOutgoing.values.contains { $0.accountId == accountId }
    }

    func beginViewing(accountId: Int, messageId: Int) {
        guard messageId > 0 else { return }
        let key = storageKey(accountId: accountId, messageId: messageId)
        activeViewerKeys.insert(key)
        if pendingIncoming[key] == nil {
            pendingIncoming[key] = PendingIncoming(accountId: accountId, messageId: messageId)
            persistIncoming()
        }
    }

    func handle(_ event: CoreEvent) {
        guard let client else { return }
        switch event.kind {
        case .overflow:
            scheduleSweep(accountId: event.contextId == 0 ? nil : event.contextId)
        case .unknown("MsgDeleted"):
            let accountId = event.contextId
            if hasPendingOutgoing(for: accountId) {
                scheduleSweep(accountId: accountId == 0 ? nil : accountId)
            }
        case .reactionsChanged, .msgsChanged:
            let accountId = event.contextId
            guard let msgId = event.msgId, msgId > 0 else {
                // Core emits MsgsChanged(chatId, 0) / (0, 0) after a synced Chat-Delete from another device.
                if event.kind == .msgsChanged, hasPendingOutgoing(for: accountId) {
                    scheduleSweep(accountId: accountId == 0 ? nil : accountId)
                }
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let message = try await client.getMessage(accountId: accountId, messageId: msgId)
                    guard message.isViewOnce, message.isOutgoing,
                        let chat = try? await client.getBasicChatInfo(accountId: accountId, chatId: message.chatId)
                    else { return }
                    await self.reconcile(message: message, chat: chat, accountId: accountId, client: client)
                } catch {
                    let key = self.storageKey(accountId: accountId, messageId: msgId)
                    if self.pendingOutgoing[key] != nil {
                        self.scheduleSweep(accountId: accountId)
                    }
                }
            }
        default:
            break
        }
    }

    func scheduleSweep(accountId: Int? = nil) {
        guard client != nil else { return }
        if sweepTask != nil {
            if !sweepPending {
                sweepPending = true
                sweepPendingAccountId = accountId
            } else if sweepPendingAccountId != accountId {
                sweepPendingAccountId = nil
            }
            return
        }
        sweepTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sweepTask = nil }
            var nextAccountId: Int? = accountId
            while !Task.isCancelled {
                guard let client = self.client else { return }
                await self.sweepAll(accountId: nextAccountId, client: client)
                guard self.sweepPending else { break }
                nextAccountId = self.sweepPendingAccountId
                self.sweepPending = false
                self.sweepPendingAccountId = nil
            }
        }
    }

    func sweepAll(accountId: Int? = nil, client: any CoreClient) async {
        // 1. Recover any View Once viewer that was interrupted before its close handler finished.
        let incoming = pendingIncoming.values.filter { accountId == nil || $0.accountId == accountId }
        for item in incoming {
            guard !Task.isCancelled else { return }
            let key = storageKey(accountId: item.accountId, messageId: item.messageId)
            guard !activeViewerKeys.contains(key) else { continue }
            do {
                let message = try await client.getMessage(accountId: item.accountId, messageId: item.messageId)
                guard message.isViewOnce else {
                    clearPendingIncoming(for: key)
                    continue
                }
                await consumeViewOnce(accountId: item.accountId, message: message, client: client)
            } catch {
                if await isMessageConfirmedAbsent(accountId: item.accountId, messageId: item.messageId, client: client) {
                    clearPendingIncoming(for: key)
                }
            }
        }

        // 2. Reconcile all tracked outgoing View Once messages (catches reactions/expiry missed while backgrounded).
        let outgoing = pendingOutgoing.values.filter { accountId == nil || $0.accountId == accountId }
        for item in outgoing {
            guard !Task.isCancelled else { return }
            let key = storageKey(accountId: item.accountId, messageId: item.messageId)
            guard pendingOutgoing[key] != nil, !inFlightDeletes.contains(key) else { continue }
            do {
                let message = try await client.getMessage(accountId: item.accountId, messageId: item.messageId)
                guard message.isViewOnce, message.isOutgoing else {
                    clearPendingOutgoing(for: key)
                    continue
                }
                let chat = try await client.getBasicChatInfo(accountId: item.accountId, chatId: message.chatId)
                await reconcile(message: message, chat: chat, accountId: item.accountId, client: client)
            } catch {
                if await isMessageConfirmedAbsent(accountId: item.accountId, messageId: item.messageId, client: client) {
                    clearPendingOutgoing(for: key)
                }
            }
        }
    }

    func reconcile(messages: [ChatMessage], chat: ChatInfo, accountId: Int, client: any CoreClient) async {
        // Recover interrupted incoming View Once items in this chat.
        for message in messages where message.isViewOnce && !message.isOutgoing && message.id > 0 {
            let key = storageKey(accountId: accountId, messageId: message.id)
            if pendingIncoming[key] != nil, !activeViewerKeys.contains(key) {
                await consumeViewOnce(accountId: accountId, message: message, client: client)
            }
        }
        guard !chat.isSelfTalk, !chat.isDeviceChat else { return }
        for message in messages where message.isViewOnce && message.isOutgoing && message.id > 0 {
            await reconcile(message: message, chat: chat, accountId: accountId, client: client)
        }
    }

    func reconcile(message: ChatMessage, chat: ChatInfo, accountId: Int, client: any CoreClient) async {
        guard message.isViewOnce, message.isOutgoing, !chat.isSelfTalk, !chat.isDeviceChat, message.id > 0 else {
            return
        }
        let key = storageKey(accountId: accountId, messageId: message.id)
        guard !inFlightDeletes.contains(key) else { return }
        trackOutgoing(accountId: accountId, messageId: message.id, recipientIds: nil)

        // Check local-only 24 h expiry first for delivered messages (state >= 26) so late reactions never delete-for-all
        // past the deadline, while unsent/failed messages are never silently cancelled.
        if message.timestamp > 0, message.state >= 26 {
            let sentAt = Date(timeIntervalSince1970: TimeInterval(message.timestamp))
            if now().timeIntervalSince(sentAt) >= maxSenderLifetime {
                await deleteLocal(accountId: accountId, message: message, client: client)
                return
            }
        }

        let viewers = MediaSpoiler.otherViewerCount(in: message)
        if chat.chatType == "Single", viewers >= 1 {
            await deleteForAllOrLocal(
                accountId: accountId, message: message, canSend: chat.canSend != false, client: client)
            return
        }
        if chat.chatType == "Group", viewers >= 1 {
            if let response = try? await client.request(
                "get_message_reactions", [accountId, message.id], as: MessageReactors.Response.self)
            {
                let viewerIds = Set(
                    response.reactionsByContact.compactMap { contactId, emojis in
                        contactId != 1 && emojis.contains(MediaSpoiler.viewedReaction) ? contactId : nil
                    })
                let requiredRecipients: [Int]
                if let snapshotted = pendingOutgoing[key]?.recipientIds, !snapshotted.isEmpty {
                    requiredRecipients = snapshotted
                } else {
                    let contactIds: [Int]?
                    if let existing = chat.contactIds {
                        contactIds = existing
                    } else {
                        contactIds = (try? await client.getFullChatById(accountId: accountId, chatId: chat.id))?.contactIds
                    }
                    requiredRecipients = (contactIds ?? []).filter { $0 != 1 }
                }
                if !requiredRecipients.isEmpty, requiredRecipients.allSatisfy(viewerIds.contains) {
                    await deleteForAllOrLocal(
                        accountId: accountId, message: message, canSend: chat.canSend != false, client: client)
                }
            }
        }
    }

    /// Purges local caches, notifies the sender when incoming, and deletes the local copy of a View Once item.
    func consumeViewOnce(accountId: Int, message: ChatMessage, client: any CoreClient) async {
        let key = storageKey(accountId: accountId, messageId: message.id)
        activeViewerKeys.remove(key)
        purgeCaches(for: message.file)
        guard message.id > 0 else {
            clearPendingIncoming(for: key)
            return
        }
        guard inFlightDeletes.insert(key).inserted else { return }
        defer { inFlightDeletes.remove(key) }
        if !message.isOutgoing {
            do {
                // Core queues the reaction as an independent outgoing message, so deleting locally right after still delivers it.
                _ = try await client.sendReaction(
                    accountId: accountId, messageId: message.id, reaction: [MediaSpoiler.viewedReaction])
            } catch {
                // Keep pendingIncoming and the local message so the next sweep retries sending the acknowledgement.
                return
            }
        }
        do {
            try await client.deleteMessages(accountId: accountId, messageIds: [message.id])
            clearPendingIncoming(for: key)
        } catch {
            // Keep pendingIncoming so the next sweep retries local deletion.
        }
    }

    private func isMessageConfirmedAbsent(accountId: Int, messageId: Int, client: any CoreClient) async -> Bool {
        guard
            let existing = try? await client.request(
                "get_existing_msg_ids", [accountId, [messageId]], as: [Int].self)
        else { return false }
        return !existing.contains(messageId)
    }

    private func deleteForAllOrLocal(
        accountId: Int, message: ChatMessage, canSend: Bool, client: any CoreClient
    ) async {
        let key = storageKey(accountId: accountId, messageId: message.id)
        guard inFlightDeletes.insert(key).inserted else { return }
        defer { inFlightDeletes.remove(key) }
        purgeCaches(for: message.file)
        if canSend {
            do {
                try await client.deleteMessagesForAll(accountId: accountId, messageIds: [message.id])
                clearPendingOutgoing(for: key)
                return
            } catch is CancellationError {
                return
            } catch {
                // Unencrypted messages cannot be deleted for all; fall back to local deletion below.
            }
        }
        if (try? await client.deleteMessages(accountId: accountId, messageIds: [message.id])) != nil {
            clearPendingOutgoing(for: key)
        }
    }

    private func deleteLocal(accountId: Int, message: ChatMessage, client: any CoreClient) async {
        let key = storageKey(accountId: accountId, messageId: message.id)
        guard inFlightDeletes.insert(key).inserted else { return }
        defer { inFlightDeletes.remove(key) }
        purgeCaches(for: message.file)
        if (try? await client.deleteMessages(accountId: accountId, messageIds: [message.id])) != nil {
            clearPendingOutgoing(for: key)
        }
    }

    private func purgeCaches(for file: String?) {
        guard let file else { return }
        BubbleImageCache.remove(file)
        SpoilerCoverCache.remove(file)
    }

    private func storageKey(accountId: Int, messageId: Int) -> String {
        "\(accountId):\(messageId)"
    }

    private func clearPendingOutgoing(for key: String) {
        guard pendingOutgoing.removeValue(forKey: key) != nil else { return }
        persistOutgoing()
    }

    private func clearPendingIncoming(for key: String) {
        guard pendingIncoming.removeValue(forKey: key) != nil else { return }
        persistIncoming()
    }

    private func persistOutgoing() {
        if let data = try? JSONEncoder().encode(pendingOutgoing) {
            defaults.set(data, forKey: Self.pendingOutgoingKey)
        }
    }

    private func persistIncoming() {
        if let data = try? JSONEncoder().encode(pendingIncoming) {
            defaults.set(data, forKey: Self.pendingIncomingKey)
        }
    }

    private static func loadMap<T: Decodable>(from defaults: UserDefaults, key: String) -> [String: T] {
        guard let data = defaults.data(forKey: key),
            let decoded = try? JSONDecoder().decode([String: T].self, from: data)
        else { return [:] }
        return decoded
    }
}
