import Chatmail
import Foundation
import Observation

/// Parsed `native.json` manifest from the root of a `webxdc-native` `.xdc` archive.
struct WebxdcNativeManifest: Sendable, Equatable {
    nonisolated static let filePath = "native.json"
    nonisolated static let maxBytes = 1_024
    nonisolated static let supportedSchema = 1

    let schema: Int
    let type: String
    let version: Int
    let aspectRatio: Double?

    nonisolated init(schema: Int, type: String, version: Int, aspectRatio: Double? = nil) {
        self.schema = schema
        self.type = type
        self.version = version
        self.aspectRatio = aspectRatio
    }

    private struct RawManifest: Decodable {
        let schema: Int
        let type: String
        let version: Int
        let aspectRatio: Double?

        private enum CodingKeys: String, CodingKey {
            case schema, type, version, aspectRatio
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schema = try container.decode(Int.self, forKey: .schema)
            type = try container.decode(String.self, forKey: .type)
            version = try container.decode(Int.self, forKey: .version)
            // Tolerate non-numeric `aspectRatio` extensions on non-html manifests; html v1 rejects nil.
            aspectRatio = try? container.decodeIfPresent(Double.self, forKey: .aspectRatio)
        }
    }

    nonisolated static func parse(_ data: Data) -> WebxdcNativeManifest? {
        guard data.count <= maxBytes,
            String(data: data, encoding: .utf8) != nil,
            let raw = try? JSONDecoder().decode(RawManifest.self, from: data),
            raw.schema == supportedSchema,
            isValidType(raw.type),
            raw.version >= 1
        else { return nil }
        return WebxdcNativeManifest(
            schema: raw.schema,
            type: raw.type,
            version: raw.version,
            aspectRatio: raw.aspectRatio
        )
    }

    nonisolated static func read(from archive: StickerPackArchive) -> WebxdcNativeManifest? {
        guard let data = archive.read(filePath, limit: maxBytes) else { return nil }
        return parse(data)
    }

    @concurrent nonisolated static func read(fromFile file: String) async throws -> WebxdcNativeManifest? {
        let data = try Data(contentsOf: URL(fileURLWithPath: file), options: .alwaysMapped)
        guard let archive = StickerPackArchive(data) else { return nil }
        return read(from: archive)
    }

    /// Lowercase ASCII matching `^[a-z][a-z0-9-]{0,31}$`.
    nonisolated static func isValidType(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...32).contains(bytes.count), (97...122).contains(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { b in
            (97...122).contains(b) || (48...57).contains(b) || b == 45
        }
    }
}

/// Supported `webxdc-native` types.
enum WebxdcNativeType: Sendable, Equatable, Hashable {
    case askV1
    case presenceV1
    case botAvatarV1
    case botConfigV1
    case assistantTaskV1
    case secretV1
    case formV1
    case htmlV1(aspectRatio: Double)

    /// Supported `(type, versions)` advertised to 1:1 bots via `capabilities` v1.
    nonisolated static let advertisedControls: [String: [Int]] = [
        "ask": [1],
        "assistant-task": [1],
        "bot-config": [1],
        "presence": [1],
        "bot-avatar": [1],
        "secret": [1],
        "form": [1],
        "html": [1],
    ]

    enum TrustRule: Sendable, Equatable {
        /// Incoming message in a 1:1 chat with a bot (`isBot == true`).
        case singleAuthorityBot
        /// Ephemeral presence channel attached to a 1:1 chat (bot-only kinds/labels still gated by `isPeerBot`).
        case presenceChannel
        /// Static read-only card fixed in the message zip; allowed in any accepted chat (never contact requests).
        case acceptedChat
    }

    nonisolated var trustRule: TrustRule {
        switch self {
        case .askV1, .botAvatarV1, .botConfigV1, .assistantTaskV1, .secretV1, .formV1:
            .singleAuthorityBot
        case .presenceV1: .presenceChannel
        case .htmlV1: .acceptedChat
        }
    }

    /// Silent bot packs run in the background (header, settings, presence) and never render as chat bubbles or WebViews.
    nonisolated var isSilent: Bool {
        switch self {
        case .presenceV1, .botAvatarV1, .botConfigV1: true
        case .askV1, .assistantTaskV1, .secretV1, .formV1, .htmlV1: false
        }
    }

    nonisolated static func resolve(_ manifest: WebxdcNativeManifest) -> WebxdcNativeType? {
        guard manifest.schema == WebxdcNativeManifest.supportedSchema else { return nil }
        switch (manifest.type, manifest.version) {
        case ("ask", 1): return .askV1
        case ("presence", 1): return .presenceV1
        case ("bot-avatar", 1): return .botAvatarV1
        case ("bot-config", 1): return .botConfigV1
        case ("assistant-task", 1): return .assistantTaskV1
        case ("secret", 1): return .secretV1
        case ("form", 1): return .formV1
        case ("html", 1):
            guard let ar = manifest.aspectRatio, ar.isFinite, ar >= 0.5, ar <= 3.0 else { return nil }
            return .htmlV1(aspectRatio: ar)
        default: return nil
        }
    }
}

/// Evaluates whether a resolved `webxdc-native` type may render natively in a given chat context.
enum WebxdcNativeTrust {
    struct Context: Sendable, Equatable {
        let isOutgoing: Bool
        let isOneToOneChat: Bool
        let isPeerBot: Bool
        let isAcceptedChat: Bool

        nonisolated init(
            isOutgoing: Bool,
            isOneToOneChat: Bool,
            isPeerBot: Bool,
            isAcceptedChat: Bool = false
        ) {
            self.isOutgoing = isOutgoing
            self.isOneToOneChat = isOneToOneChat
            self.isPeerBot = isPeerBot
            self.isAcceptedChat = isAcceptedChat
        }
    }

    nonisolated static func allows(_ type: WebxdcNativeType, in context: Context) -> Bool {
        switch type.trustRule {
        case .singleAuthorityBot:
            return !context.isOutgoing && context.isOneToOneChat && context.isPeerBot
        case .presenceChannel:
            return context.isOneToOneChat
        case .acceptedChat:
            return context.isAcceptedChat
        }
    }
}

/// Caches the parsed `native.json` type per `(accountId, messageId)` so bubbles avoid re-reading `.xdc` zips.
@MainActor @Observable final class WebxdcNativeStore {
    static let shared = WebxdcNativeStore()

    enum Resolution: Sendable, Equatable {
        case supported(WebxdcNativeType)
        case unsupported
    }

    private var resolutions: [WebxdcStore.Key: Resolution] = [:]
    private(set) var revision = 0
    @ObservationIgnored private var inFlight: [WebxdcStore.Key: (id: UUID, task: Task<WebxdcNativeType?, Never>)] = [:]

    private init() {}

    func resolution(accountId: Int, messageId: Int) -> Resolution? {
        resolutions[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func nativeType(accountId: Int, messageId: Int) -> WebxdcNativeType? {
        if case .supported(let type) = resolution(accountId: accountId, messageId: messageId) {
            return type
        }
        return nil
    }

    func forget(accountId: Int) {
        let before = resolutions.count
        resolutions = resolutions.filter { $0.key.accountId != accountId }
        if resolutions.count != before { revision += 1 }
        for (key, entry) in inFlight where key.accountId == accountId {
            entry.task.cancel()
        }
        inFlight = inFlight.filter { $0.key.accountId != accountId }
    }

    /// Reads `native.json` from the downloaded `.xdc` zip once and caches the result.
    /// If the file cannot be read yet, leaves no cached resolution so the next appearance retries.
    @discardableResult
    func load(accountId: Int, messageId: Int, file: String?) async -> WebxdcNativeType? {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if let cached = resolutions[key] {
            if case .supported(let type) = cached { return type }
            return nil
        }
        if let existing = inFlight[key] {
            return await existing.task.value
        }
        guard let file else { return nil }
        let token = UUID()
        let task = Task<WebxdcNativeType?, Never> { [weak self] in
            defer {
                if self?.inFlight[key]?.id == token { self?.inFlight[key] = nil }
            }
            do {
                let manifest = try await WebxdcNativeManifest.read(fromFile: file)
                guard let self, !Task.isCancelled else { return nil }
                var resolved = manifest.flatMap(WebxdcNativeType.resolve)
                if case .htmlV1(let aspectRatio) = resolved {
                    let validPackage = await Self.validateHtmlPackage(file: file, aspectRatio: aspectRatio)
                    guard !Task.isCancelled else { return nil }
                    if !validPackage { resolved = nil }
                }
                let next: Resolution = resolved.map(Resolution.supported) ?? .unsupported
                if self.resolutions[key] != next {
                    self.resolutions[key] = next
                    self.revision += 1
                }
                return resolved
            } catch {
                // File may not be readable yet; leave uncached so the next appearance retries.
                return nil
            }
        }
        inFlight[key] = (token, task)
        return await task.value
    }

    @concurrent private nonisolated static func validateHtmlPackage(file: String, aspectRatio: Double) async -> Bool {
        HtmlCardModel.loadPackage(fromFile: file, aspectRatio: aspectRatio) != nil
    }

    enum ClearHistoryError: Error {
        case incompleteRead
    }

    struct ClearHistoryPlan: Sendable, Equatable {
        let deleteIds: [Int]
        let retainedSilentAnchors: Bool
    }

    /// Synchronous cached check for a verified human 1:1 Live Status anchor (`.presenceV1` via `native.json` on disk).
    func isCachedLiveStatusAnchor(
        _ message: ChatMessage, accountId: Int, isSingle: Bool, isPeerBot: Bool
    ) -> Bool {
        guard isSingle, !isPeerBot,
            message.viewType == "Webxdc", (message.downloadState ?? "Done") == "Done",
            let file = message.file, FileManager.default.fileExists(atPath: file)
        else { return false }
        return nativeType(accountId: accountId, messageId: message.id) == .presenceV1
    }

    /// True for a verified human 1:1 Live Status anchor (`.presenceV1` via `native.json` on disk; never filename alone).
    static func isLiveStatusAnchor(
        _ message: ChatMessage, accountId: Int, isSingle: Bool, isPeerBot: Bool
    ) async -> Bool {
        guard isSingle, !isPeerBot,
            message.viewType == "Webxdc", (message.downloadState ?? "Done") == "Done",
            let file = message.file, FileManager.default.fileExists(atPath: file)
        else { return false }
        return await WebxdcNativeStore.shared.load(accountId: accountId, messageId: message.id, file: file)
            == .presenceV1
    }

    /// True for an incoming silent `webxdc-native` bot pack (`.presence.xdc`, `.avatar.xdc`, `.config.xdc`),
    /// optionally including unresolved pending pre-messages under 1 MiB.
    static func isSilentApp(
        _ message: ChatMessage,
        client: any CoreClient,
        accountId: Int,
        knownBot: Bool? = nil,
        includePendingPreMessages: Bool = false
    ) async -> Bool {
        guard !message.isOutgoing else { return false }
        if let knownBot, !knownBot { return false }
        let isDownloadedWebxdc = message.viewType == "Webxdc" && (message.downloadState ?? "Done") == "Done"
        let hasFileOnDisk = message.file.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let isSilent: Bool
        if isDownloadedWebxdc && hasFileOnDisk {
            // Downloaded archives on disk must verify via `native.json` so disguised filenames never masquerade as silent.
            if let nativeType = await WebxdcNativeStore.shared.load(
                accountId: accountId, messageId: message.id, file: message.file)
            {
                isSilent = nativeType.isSilent
            } else {
                isSilent = false
            }
        } else if message.isSilentNativeWebxdcCandidate || (includePendingPreMessages && message.isPendingWebxdcPreMessage) {
            isSilent = true
        } else {
            isSilent = false
        }
        guard isSilent else { return false }
        if let knownBot { return knownBot }
        return (try? await client.peerContact(accountId: accountId, contactId: message.fromId))?.isBot == true
    }

    /// Computes which message ids are safe to delete when clearing a chat's history. For 1:1 bot chats, preserves
    /// silent `webxdc-native` packs (and pending pre-messages up to 1 MiB, or 8 MiB for `.avatar.xdc` packs) so
    /// presence, avatar and config survive. Throws on any incomplete read so a transient failure never deletes bot anchors.
    static func clearHistoryPlan(client: any CoreClient, accountId: Int, chatId: Int) async throws -> ClearHistoryPlan {
        let chat = try await client.getBasicChatInfo(accountId: accountId, chatId: chatId)
        let ids = try await client.getMessageIds(accountId: accountId, chatId: chatId)
        guard !ids.isEmpty else { return ClearHistoryPlan(deleteIds: [], retainedSilentAnchors: false) }
        guard chat.chatType == "Single", !chat.isSelfTalk, !chat.isDeviceChat else {
            return ClearHistoryPlan(deleteIds: ids, retainedSilentAnchors: false)
        }

        let contactIds = try await client.request("get_chat_contacts", [accountId, chatId], as: [Int].self)
        guard let peerId = contactIds.first(where: { $0 != 1 }) else {
            throw ClearHistoryError.incompleteRead
        }
        let peer = try await client.peerContact(accountId: accountId, contactId: peerId)
        if !peer.isBot {
            return try await clearHumanHistoryPlan(client: client, accountId: accountId, chatId: chatId, ids: ids)
        }

        // shortcut: clear keeps every silent pack and pending pre-message <= 1 MiB; prune superseded config cards if bots resend them per /config.
        var clearable: [Int] = []
        var retained = false
        var offset = 0
        while offset < ids.count {
            let batch = Array(ids[offset..<min(offset + 200, ids.count)])
            offset += batch.count
            let byId = try await client.getMessages(accountId: accountId, messageIds: batch)
            for id in batch {
                guard case .message(let message) = byId[id] else {
                    throw ClearHistoryError.incompleteRead
                }
                if await isSilentApp(
                    message, client: client, accountId: accountId, knownBot: true, includePendingPreMessages: true)
                {
                    retained = true
                    continue
                }
                // If a downloaded incoming Webxdc archive exists on disk but could not be parsed yet (uncached),
                // abort instead of risking deletion of a renamed silent pack.
                if !message.isOutgoing, message.viewType == "Webxdc", (message.downloadState ?? "Done") == "Done",
                    let file = message.file, FileManager.default.fileExists(atPath: file),
                    WebxdcNativeStore.shared.resolution(accountId: accountId, messageId: message.id) == nil
                {
                    throw ClearHistoryError.incompleteRead
                }
                clearable.append(id)
            }
        }
        return ClearHistoryPlan(deleteIds: clearable, retainedSilentAnchors: retained)
    }

    /// For 1:1 human chats, preserves only the winning verified `.presenceV1` anchor so Live Status survives Clear Chat.
    private static func clearHumanHistoryPlan(
        client: any CoreClient, accountId: Int, chatId: Int, ids: [Int]
    ) async throws -> ClearHistoryPlan {
        let webxdcIds =
            (try? await client.request(
                "get_chat_media", [accountId, chatId, "Webxdc", nil as String?, nil as String?], as: [Int].self)) ?? []
        guard !webxdcIds.isEmpty else { return ClearHistoryPlan(deleteIds: ids, retainedSilentAnchors: false) }
        let byId = try await client.getMessages(accountId: accountId, messageIds: Array(webxdcIds.suffix(64)))
        let configuredAddr = try? await client.getConfig(accountId: accountId, key: "configured_addr")
        let selfAddr: String
        if let configuredAddr, !configuredAddr.isEmpty {
            selfAddr = configuredAddr
        } else {
            selfAddr = (try? await client.getContact(accountId: accountId, contactId: 1))?.address ?? ""
        }
        let selfTag = LivePresence.selfTag(address: selfAddr)
        var candidates: [LivePresence.AnchorCandidate] = []
        for id in webxdcIds.suffix(64) {
            guard case .message(let message) = byId[id] else { continue }
            guard await isLiveStatusAnchor(message, accountId: accountId, isSingle: true, isPeerBot: false) else {
                continue
            }
            let tag = message.isOutgoing ? selfTag : LivePresence.selfTag(address: message.sender.address)
            candidates.append(
                LivePresence.AnchorCandidate(
                    messageId: message.id, senderTag: tag, timestamp: message.timestamp, isOutgoing: message.isOutgoing))
        }
        let resolvedCandidates = await PresenceStore.resolveAnchorTieBreakers(
            candidates: candidates, accountId: accountId, client: client)
        guard let winner = LivePresence.chooseAnchor(candidates: resolvedCandidates) else {
            return ClearHistoryPlan(deleteIds: ids, retainedSilentAnchors: false)
        }
        let clearable = ids.filter { $0 != winner.messageId }
        return ClearHistoryPlan(deleteIds: clearable, retainedSilentAnchors: true)
    }
}

/// Shared plain-text sanitizer for `webxdc-native` specs (strips Cc, bidi marks, optional U+2028/U+2029, preserves ZWJ/VS).
enum WebxdcTextSanitizer {
    private nonisolated static func isECMAScriptWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0009...0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private nonisolated static func trimECMAScript(_ scalars: String.UnicodeScalarView) -> String {
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end && isECMAScriptWhitespace(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            guard isECMAScriptWhitespace(scalars[prev]) else { break }
            end = prev
        }
        return String(scalars[start..<end])
    }

    nonisolated static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x061C
            || v == 0x200E || v == 0x200F
            || (0x202A...0x202E).contains(v)
            || (0x2066...0x2069).contains(v)
    }

    nonisolated static func isDisallowedControl(
        _ scalar: Unicode.Scalar, multiline: Bool, allowTab: Bool = false, stripLineSeparators: Bool = true
    ) -> Bool {
        let v = scalar.value
        if multiline && (v == 0x000A || (allowTab && v == 0x0009)) { return false }
        if stripLineSeparators && (v == 0x2028 || v == 0x2029) { return true }
        return v <= 0x001F || (0x007F...0x009F).contains(v)
    }

    nonisolated static func sanitize(
        _ value: String,
        minCodePoints: Int = 1,
        maxCodePoints: Int,
        multiline: Bool = false,
        allowTab: Bool = false,
        normalizeLineEndings: Bool = false,
        trim: Bool = true,
        stripLineSeparators: Bool = true
    ) -> String? {
        let input =
            normalizeLineEndings
            ? value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : value
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(input.unicodeScalars.count)
        for scalar in input.unicodeScalars {
            if isBidiControl(scalar)
                || isDisallowedControl(
                    scalar, multiline: multiline, allowTab: allowTab, stripLineSeparators: stripLineSeparators)
            {
                continue
            }
            scalars.append(scalar)
        }
        let cleaned = trim ? trimECMAScript(scalars) : String(scalars)
        let count = cleaned.unicodeScalars.count
        guard count >= minCodePoints, count <= maxCodePoints else { return nil }
        return cleaned
    }
}

/// Where opening a `Webxdc` message from a notification or service pill should land.
enum WebxdcOpenDestination: Sendable, Equatable {
    /// Hidden silent bot pack (`presence`, `bot-avatar`, `bot-config`): never open HTML or scroll to it.
    case ignore
    /// Native inline card (`ask` v1, Digues Poll, sticker pack/catalog): scroll to the bubble in the chat.
    case scrollToMessage(Int)
    /// Ordinary WebXDC app: open in the WebView runner.
    case webApp(messageId: Int, href: String?)
}

/// Profile-aware destination resolver shared by notification taps and `WebxdcInfoMessage` service pills.
@MainActor enum WebxdcRouting {
    static func destination(
        for target: ChatMessage,
        accountId: Int,
        href: String?,
        isOneToOneBotChat: Bool,
        isSingleChat: Bool = true,
        client: any CoreClient,
        isStickerCatalog: (String?, String?) -> Bool = { _, _ in false }
    ) async -> WebxdcOpenDestination {
        if !target.isOutgoing, isOneToOneBotChat {
            let isDownloadedWebxdc = target.viewType == "Webxdc" && (target.downloadState ?? "Done") == "Done"
            let hasFileOnDisk = target.file.map { FileManager.default.fileExists(atPath: $0) } ?? false
            if isDownloadedWebxdc && hasFileOnDisk {
                if let nativeType = await WebxdcNativeStore.shared.load(
                    accountId: accountId, messageId: target.id, file: target.file)
                {
                    if nativeType.isSilent { return .ignore }
                    if nativeType == .askV1 || nativeType == .secretV1 || nativeType == .formV1
                        || nativeType == .assistantTaskV1
                    {
                        return .scrollToMessage(target.id)
                    }
                }
            } else if target.isSilentNativeWebxdcCandidate {
                return .ignore
            }
        } else if !isOneToOneBotChat,
            await WebxdcNativeStore.isLiveStatusAnchor(
                target, accountId: accountId, isSingle: isSingleChat, isPeerBot: false)
        {
            return .ignore
        }
        if StickerPackInstall.isPack(target.fileName) {
            return .scrollToMessage(target.id)
        }
        if (target.downloadState ?? "Done") == "Done" {
            let info: WebxdcInfo?
            if let cached = WebxdcStore.shared.info(accountId: accountId, messageId: target.id) {
                info = cached
            } else {
                info = try? await client.request("get_webxdc_info", [accountId, target.id], as: WebxdcInfo.self)
            }
            if PollSchema.isDiguesPoll(info) || isStickerCatalog(target.fileName, info?.name) {
                return .scrollToMessage(target.id)
            }
        }
        return .webApp(messageId: target.id, href: href)
    }
}
