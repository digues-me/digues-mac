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
        guard sidHex.count == 32, let sidBytes = decodeHex(sidHex),
            headerBytes + body.count <= maxBytes
        else { return nil }
        var out = Data(capacity: headerBytes + body.count)
        out.append(controlType)
        out.append(sidBytes)
        var bigEndianSeq = seq.bigEndian
        withUnsafeBytes(of: &bigEndianSeq) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }

    nonisolated static func decodeControl(_ data: Data) -> WebxdcRealtimeFrame? {
        guard data.count >= headerBytes, data.count <= maxBytes else { return nil }
        let start = data.startIndex
        guard data[start] == controlType else { return nil }

        let sidSlice = data[start + 1..<start + 17]
        let sid = sidSlice.map { String(format: "%02x", $0) }.joined()
        let seq =
            (UInt32(data[start + 17]) << 24)
            | (UInt32(data[start + 18]) << 16)
            | (UInt32(data[start + 19]) << 8)
            | UInt32(data[start + 20])
        let body = Data(data[start + headerBytes..<data.endIndex])
        return WebxdcRealtimeFrame(type: controlType, sid: sid, seq: seq, body: body)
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
    case uploading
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
        case .typing, .recordingVoice, .recordingVideo, .uploading, .idle: false
        case .thinking, .searching, .working, .waitingForUser, .speaking, .done, .error: true
        }
    }

    var localizedFallbackLabel: String? {
        switch self {
        case .idle: nil
        case .typing: String(localized: "Typing…")
        case .recordingVoice: String(localized: "Recording voice…")
        case .recordingVideo: String(localized: "Recording video…")
        case .uploading: String(localized: "Uploading…")
        case .thinking: String(localized: "Thinking…")
        case .searching: String(localized: "Searching…")
        case .working: String(localized: "Working…")
        case .waitingForUser: String(localized: "Waiting for you…")
        case .speaking: String(localized: "Speaking…")
        case .done: String(localized: "Done")
        case .error: String(localized: "Error")
        }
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
            let rawKind = root["kind"] as? String,
            let kind = PresenceKind(rawValue: rawKind)
        else { return nil }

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

/// Pure reducer tracking monotonic `n` per `sid` across `webxdc_realtime` presence frames.
struct PresenceFrameReducer: Sendable, Equatable {
    nonisolated static let maxTrackedSids = 32
    private(set) var lastSeqBySid: [String: UInt32] = [:]
    private var sidOrder: [String] = []
    private(set) var current: PresenceEvent?

    mutating func apply(_ frameData: Data, isBot: Bool, isGroup: Bool) -> PresenceEvent? {
        guard let frame = WebxdcRealtimeFrame.decodeControl(frameData) else { return nil }
        if let prev = lastSeqBySid[frame.sid], frame.seq <= prev { return nil }
        guard let event = PresenceEvent.parse(frame.body, isBot: isBot, isGroup: isGroup) else { return nil }
        if lastSeqBySid[frame.sid] == nil {
            sidOrder.append(frame.sid)
            if sidOrder.count > Self.maxTrackedSids {
                let evicted = sidOrder.removeFirst()
                lastSeqBySid.removeValue(forKey: evicted)
            }
        }
        lastSeqBySid[frame.sid] = frame.seq
        current = event
        return event
    }
}
