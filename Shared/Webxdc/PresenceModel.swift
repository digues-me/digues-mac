import Foundation

/// 21-byte binary envelope for `webxdc_realtime` (`spec/core.md` section 6).
struct WebxdcRealtimeFrame: Sendable, Equatable {
    nonisolated static let headerBytes = 21
    nonisolated static let maxBytes = 128_000
    nonisolated static let controlType: UInt8 = 0x01

    let type: UInt8
    let sid: String
    let seq: UInt32
    let body: Data

    nonisolated static func encodeControl(sidHex: String, seq: UInt32, body: Data) -> Data? {
        encode(type: controlType, sidHex: sidHex, seq: seq, body: body)
    }

    nonisolated static func encode(type: UInt8, sidHex: String, seq: UInt32, body: Data) -> Data? {
        guard sidHex.count == 32, let sidBytes = decodeHex(sidHex),
            headerBytes + body.count <= maxBytes
        else { return nil }
        var out = Data(capacity: headerBytes + body.count)
        out.append(type)
        out.append(sidBytes)
        var bigEndianSeq = seq.bigEndian
        withUnsafeBytes(of: &bigEndianSeq) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }

    nonisolated static func decodeControl(_ data: Data) -> WebxdcRealtimeFrame? {
        guard let frame = decodeAny(data), frame.type == controlType else { return nil }
        return frame
    }

    nonisolated static func decodeAny(_ data: Data) -> WebxdcRealtimeFrame? {
        guard data.count >= headerBytes, data.count <= maxBytes else { return nil }
        let start = data.startIndex
        let type = data[start]

        let sidSlice = data[start + 1..<start + 17]
        let sid = sidSlice.map { String(format: "%02x", $0) }.joined()
        let seq =
            (UInt32(data[start + 17]) << 24)
            | (UInt32(data[start + 18]) << 16)
            | (UInt32(data[start + 19]) << 8)
            | UInt32(data[start + 20])
        let body = Data(data[start + headerBytes..<data.endIndex])
        return WebxdcRealtimeFrame(type: type, sid: sid, seq: seq, body: body)
    }

    private nonisolated static func decodeHex(_ hex: String) -> Data? {
        var bytes = Data(capacity: 16)
        var index = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16),
                hex[index..<next].allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })
            else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}

/// Activity states defined by `webxdc-native` `presence` v1.
enum PresenceKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case typing
    case recordingVoice = "recording_voice"
    case recordingVideo = "recording_video"
    case choosingSticker = "choosing_sticker"
    case choosingGif = "choosing_gif"
    case uploading
    case uploadingPhoto = "uploading_photo"
    case uploadingVideo = "uploading_video"
    case uploadingFile = "uploading_file"
    case idle
    case thinking
    case searching
    case working
    case waitingForUser = "waiting_for_user"
    case speaking
    case done
    case error

    nonisolated var isBotOnly: Bool {
        switch self {
        case .typing, .recordingVoice, .recordingVideo, .choosingSticker, .choosingGif,
            .uploading, .uploadingPhoto, .uploadingVideo, .uploadingFile, .idle:
            false
        case .thinking, .searching, .working, .waitingForUser, .speaking, .done, .error:
            true
        }
    }

    var localizedFallbackLabel: String? {
        switch self {
        case .idle: nil
        case .typing: String(localized: "typing")
        case .recordingVoice: String(localized: "recording audio")
        case .recordingVideo: String(localized: "recording video")
        case .choosingSticker: String(localized: "choosing a sticker")
        case .choosingGif: String(localized: "choosing a GIF")
        case .uploading, .uploadingFile: String(localized: "sending file")
        case .uploadingPhoto: String(localized: "sending photo")
        case .uploadingVideo: String(localized: "sending video")
        case .thinking: String(localized: "Thinking…")
        case .searching: String(localized: "Searching…")
        case .working: String(localized: "Working…")
        case .waitingForUser: String(localized: "Waiting for you…")
        case .speaking: String(localized: "Speaking…")
        case .done: String(localized: "Done")
        case .error: String(localized: "Error")
        }
    }

    /// Picks the specific upload activity for an outgoing attachment batch, or `nil` for instant stickers/voice notes.
    nonisolated static func uploadingKind(for viewtypes: [String]) -> PresenceKind? {
        guard !viewtypes.isEmpty else { return nil }
        if viewtypes.allSatisfy({ $0 == "Sticker" || $0 == "Voice" }) { return nil }
        if viewtypes.allSatisfy({ $0 == "Image" || $0 == "Gif" }) { return .uploadingPhoto }
        if viewtypes.allSatisfy({ $0 == "Video" }) { return .uploadingVideo }
        if viewtypes.allSatisfy({ $0 == "File" || $0 == "Audio" }) { return .uploadingFile }
        return .uploading
    }
}

/// Validated `presence` v1 event decoded from a `0x01` realtime control frame.
struct PresenceEvent: Sendable, Equatable {
    nonisolated static let defaultTTLMs = 6_000
    nonisolated static let minTTLMs = 1_000
    nonisolated static let maxTTLMs = 15_000

    let kind: PresenceKind
    let actor: String?
    let label: String?
    let ttlMs: Int
    let from: String?

    init(kind: PresenceKind, actor: String?, label: String?, ttlMs: Int, from: String? = nil) {
        self.kind = kind
        self.actor = actor
        self.label = label
        self.ttlMs = ttlMs
        self.from = from
    }

    nonisolated static func parse(_ data: Data, isBot: Bool, isGroup: Bool) -> PresenceEvent? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let vNum = root["v"] as? NSNumber, CFGetTypeID(vNum) != CFBooleanGetTypeID(),
            vNum.doubleValue == Double(vNum.intValue), vNum.intValue == 1,
            let t = root["t"] as? String, t == "presence",
            let rawKind = root["kind"] as? String
        else { return nil }

        let kind: PresenceKind
        if let direct = PresenceKind(rawValue: rawKind) {
            kind = direct
        } else if let rawFallback = root["fallback"] as? String,
            let fallback = PresenceKind(rawValue: rawFallback)
        {
            kind = fallback
        } else {
            return nil
        }

        if !isBot && kind.isBotOnly { return nil }

        let ttlMs: Int
        if let rawTTL = root["ttlMs"], !(rawTTL is NSNull) {
            guard let num = rawTTL as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
                num.doubleValue == Double(num.intValue),
                (minTTLMs...maxTTLMs).contains(num.intValue)
            else { return nil }
            ttlMs = num.intValue
        } else {
            ttlMs = defaultTTLMs
        }

        let label: String?
        if isBot, let rawLabel = root["label"], !(rawLabel is NSNull) {
            guard let str = rawLabel as? String,
                let clean = sanitizeSingleLine(str, minLength: 1, maxLength: 60)
            else { return nil }
            label = clean
        } else {
            label = nil
        }

        let actor: String?
        if isGroup, let rawActor = root["actor"], !(rawActor is NSNull) {
            guard let str = rawActor as? String,
                let clean = sanitizeSingleLine(str, minLength: 1, maxLength: 64)
            else { return nil }
            actor = clean
        } else {
            actor = nil
        }

        let from: String?
        if !isBot, let rawFrom = root["from"], !(rawFrom is NSNull) {
            guard let str = rawFrom as? String,
                let clean = sanitizeSingleLine(str, minLength: 1, maxLength: 64)
            else { return nil }
            from = clean
        } else {
            from = nil
        }

        return PresenceEvent(kind: kind, actor: actor, label: label, ttlMs: ttlMs, from: from)
    }

    /// Plain-text sanitization per `spec/core.md` section 5 (strips Cc, bidi marks, U+2028/U+2029; preserves ZWJ/VS).
    nonisolated static func sanitizeSingleLine(_ value: String, minLength: Int, maxLength: Int) -> String? {
        WebxdcTextSanitizer.sanitize(
            value, minCodePoints: minLength, maxCodePoints: maxLength, multiline: false, stripLineSeparators: true)
    }
}

/// Pure reducer tracking monotonic `n` per `sid` across `webxdc_realtime` presence and online frames.
struct PresenceFrameReducer: Sendable, Equatable {
    struct AppliedFrame: Sendable, Equatable {
        let sid: String
        let event: PresenceEvent
    }

    struct AppliedOnlineFrame: Sendable, Equatable {
        let sid: String
        let heartbeat: LivePresence.OnlineHeartbeat
    }

    nonisolated static let maxTrackedSids = 32
    private(set) var lastSeqBySid: [String: UInt32] = [:]
    private var sidOrder: [String] = []
    private(set) var current: PresenceEvent?

    mutating func apply(_ frameData: Data, isBot: Bool, isGroup: Bool) -> PresenceEvent? {
        applyFrame(frameData, isBot: isBot, isGroup: isGroup)?.event
    }

    mutating func applyFrame(
        _ frameData: Data, isBot: Bool, isGroup: Bool, ignoreFrom: String? = nil
    ) -> AppliedFrame? {
        guard let frame = WebxdcRealtimeFrame.decodeControl(frameData) else { return nil }
        guard let event = PresenceEvent.parse(frame.body, isBot: isBot, isGroup: isGroup) else { return nil }
        if !isBot {
            if let ignoreFrom {
                guard let from = event.from, from != ignoreFrom else { return nil }
            }
        }
        guard record(sid: frame.sid, seq: frame.seq) else { return nil }
        current = event
        return AppliedFrame(sid: frame.sid, event: event)
    }

    mutating func applyOnlineFrame(_ frameData: Data, ignoreFrom: String) -> AppliedOnlineFrame? {
        guard let frame = WebxdcRealtimeFrame.decodeControl(frameData) else { return nil }
        guard let heartbeat = LivePresence.OnlineHeartbeat.parse(frame.body),
            heartbeat.from != ignoreFrom
        else { return nil }
        guard record(sid: frame.sid, seq: frame.seq) else { return nil }
        return AppliedOnlineFrame(sid: frame.sid, heartbeat: heartbeat)
    }

    private mutating func record(sid: String, seq: UInt32) -> Bool {
        if let prev = lastSeqBySid[sid], seq <= prev { return false }
        if lastSeqBySid[sid] == nil {
            sidOrder.append(sid)
            if sidOrder.count > Self.maxTrackedSids {
                let evicted = sidOrder.removeFirst()
                lastSeqBySid.removeValue(forKey: evicted)
            }
        }
        lastSeqBySid[sid] = seq
        return true
    }
}
