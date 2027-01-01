import Foundation

/// Lifecycle state for `webxdc-native` `assistant-task` v1.
enum AssistantTaskState: String, Sendable, Equatable, Hashable {
    case running
    case waiting
    case done
    case stopped
    case failed

    nonisolated var isTerminal: Bool {
        switch self {
        case .done, .stopped, .failed: true
        case .running, .waiting: false
        }
    }

    nonisolated var isActive: Bool { !isTerminal }
}

/// Step state for `webxdc-native` `assistant-task` v1.
enum AssistantTaskStepState: String, Sendable, Equatable, Hashable {
    case pending
    case running
    case done
    case failed
    case skipped
}

/// Validated step item inside an `assistant-task` v1 snapshot.
struct AssistantTaskStep: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let state: AssistantTaskStepState
}

/// Validated `assistant-task` v1 snapshot from the bot.
struct AssistantTaskSnapshot: Sendable, Equatable {
    let seq: Int
    let state: AssistantTaskState
    let title: String
    let statusLine: String?
    let phrases: [String]?
    let progress: Double?
    let canStop: Bool
    let steps: [AssistantTaskStep]?
    let resultSummary: String?
}

/// Validated ephemeral `task_tick` realtime control payload (`0x01`).
struct AssistantTaskTick: Sendable, Equatable {
    let seq: Int
    let statusLine: String?
    let phrases: [String]?
    let progress: Double?
}

/// Reduced client state for one `assistant-task` v1 card.
struct AssistantTaskReducedState: Sendable, Equatable {
    let snapshot: AssistantTaskSnapshot?
    let stopRequested: Bool
    let liveSeq: Int?
    let liveStatusLine: String?
    let livePhrases: [String]?
    let liveProgress: Double?

    var effectiveStatusLine: String? {
        if snapshot?.state.isTerminal == true { return snapshot?.statusLine }
        return liveStatusLine ?? snapshot?.statusLine
    }

    var effectivePhrases: [String]? {
        if snapshot?.state.isTerminal == true { return nil }
        return livePhrases ?? snapshot?.phrases
    }

    var effectiveProgress: Double? {
        if snapshot?.state.isTerminal == true { return nil }
        return liveProgress ?? snapshot?.progress
    }
}

/// Pure parsers, reducer, and encoders for `webxdc-native` `assistant-task` v1.
enum AssistantTaskModel {
    private static let stepIdRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,32}$")

    nonisolated static func parseSnapshot(_ payload: [String: Any]) -> AssistantTaskSnapshot? {
        guard let v = intValue(payload["v"]), v == 1,
            let seq = intValue(payload["seq"]), seq >= 1,
            let rawState = payload["state"] as? String,
            let state = AssistantTaskState(rawValue: rawState),
            let rawTitle = payload["title"] as? String,
            let title = sanitizeSingleLine(rawTitle, maxLen: 80)
        else { return nil }

        let statusLine: String?
        if let raw = payload["statusLine"], !(raw is NSNull) {
            guard let str = raw as? String, let clean = sanitizeSingleLine(str, maxLen: 160) else { return nil }
            statusLine = clean
        } else {
            statusLine = nil
        }

        let phrases: [String]?
        if let raw = payload["phrases"], !(raw is NSNull) {
            guard let parsed = parsePhrases(raw) else { return nil }
            phrases = parsed
        } else {
            phrases = nil
        }

        let progress: Double?
        if let raw = payload["progress"], !(raw is NSNull) {
            guard let parsed = parseProgress(raw) else { return nil }
            progress = parsed
        } else {
            progress = nil
        }

        let canStop: Bool
        if let raw = payload["canStop"], !(raw is NSNull) {
            guard let boolVal = raw as? Bool else { return nil }
            canStop = boolVal
        } else {
            canStop = false
        }

        let steps: [AssistantTaskStep]?
        if let raw = payload["steps"], !(raw is NSNull) {
            guard let parsed = parseSteps(raw) else { return nil }
            steps = parsed
        } else {
            steps = nil
        }

        let resultSummary: String?
        if let raw = payload["resultSummary"], !(raw is NSNull) {
            guard let str = raw as? String, let clean = sanitizeMultiline(str, maxLen: 500) else { return nil }
            resultSummary = clean
        } else {
            resultSummary = nil
        }

        return AssistantTaskSnapshot(
            seq: seq,
            state: state,
            title: title,
            statusLine: statusLine,
            phrases: phrases,
            progress: progress,
            canStop: canStop,
            steps: steps,
            resultSummary: resultSummary
        )
    }

    nonisolated static func isStopAction(_ payload: [String: Any]) -> Bool {
        guard let v = intValue(payload["v"]), v == 1,
            let action = payload["action"] as? String, action == "stop"
        else { return false }
        return true
    }

    nonisolated static func parseTick(_ data: Data) -> AssistantTaskTick? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseTick(root)
    }

    nonisolated static func parseTick(_ payload: [String: Any]) -> AssistantTaskTick? {
        guard let v = intValue(payload["v"]), v == 1,
            let t = payload["t"] as? String, t == "task_tick",
            let seq = intValue(payload["seq"]), seq >= 1
        else { return nil }

        let statusLine: String?
        if let raw = payload["statusLine"], !(raw is NSNull) {
            guard let str = raw as? String, let clean = sanitizeSingleLine(str, maxLen: 160) else { return nil }
            statusLine = clean
        } else {
            statusLine = nil
        }

        let phrases: [String]?
        if let raw = payload["phrases"], !(raw is NSNull) {
            guard let parsed = parsePhrases(raw) else { return nil }
            phrases = parsed
        } else {
            phrases = nil
        }

        let progress: Double?
        if let raw = payload["progress"], !(raw is NSNull) {
            guard let parsed = parseProgress(raw) else { return nil }
            progress = parsed
        } else {
            progress = nil
        }

        guard statusLine != nil || phrases != nil || progress != nil else { return nil }
        return AssistantTaskTick(seq: seq, statusLine: statusLine, phrases: phrases, progress: progress)
    }

    nonisolated static func reduce(
        _ updates: [[String: Any]], initial: AssistantTaskReducedState? = nil
    ) -> AssistantTaskReducedState {
        var snapshot: AssistantTaskSnapshot? = initial?.snapshot
        var stopRequested = initial?.stopRequested ?? false

        for item in updates {
            let payload = (item["payload"] as? [String: Any]) ?? item
            if isStopAction(payload) {
                if let current = snapshot, current.state.isActive, current.canStop {
                    stopRequested = true
                }
                continue
            }
            guard let next = parseSnapshot(payload) else { continue }
            if let current = snapshot {
                if current.state.isTerminal { continue }
                if next.seq <= current.seq { continue }
            }
            snapshot = next
            if next.state.isTerminal {
                stopRequested = false
            }
        }

        return AssistantTaskReducedState(
            snapshot: snapshot,
            stopRequested: stopRequested,
            liveSeq: nil,
            liveStatusLine: nil,
            livePhrases: nil,
            liveProgress: nil
        )
    }

    nonisolated static func maxSerial(in updates: [[String: Any]], startingFrom baseline: Int = 0) -> Int {
        var best = baseline
        for item in updates {
            if let serial = intValue(item["serial"]), serial > best {
                best = serial
            }
        }
        return best
    }

    nonisolated static func applyTick(
        _ state: AssistantTaskReducedState, tick: AssistantTaskTick
    ) -> AssistantTaskReducedState {
        guard let snap = state.snapshot, snap.state.isActive, tick.seq >= snap.seq else { return state }
        if let existingSeq = state.liveSeq, tick.seq < existingSeq { return state }
        return AssistantTaskReducedState(
            snapshot: snap,
            stopRequested: state.stopRequested,
            liveSeq: tick.seq,
            liveStatusLine: tick.statusLine ?? state.liveStatusLine,
            livePhrases: tick.phrases ?? state.livePhrases,
            liveProgress: tick.progress ?? state.liveProgress
        )
    }

    nonisolated static func encodeStopUpdateJSON() -> String {
        let obj: [String: Any] = [
            "payload": ["v": 1, "action": "stop"],
            "summary": "Stop requested",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
            let str = String(data: data, encoding: .utf8)
        else {
            return #"{"payload":{"v":1,"action":"stop"},"summary":"Stop requested"}"#
        }
        return str
    }

    // MARK: - Helpers

    private nonisolated static func intValue(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
            num.doubleValue == Double(num.intValue)
        else { return nil }
        return num.intValue
    }

    private nonisolated static func parseProgress(_ raw: Any) -> Double? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d <= 1 else { return nil }
        return d
    }

    private nonisolated static func parsePhrases(_ raw: Any) -> [String]? {
        guard let arr = raw as? [Any], (1...8).contains(arr.count) else { return nil }
        var out: [String] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let str = item as? String, let clean = sanitizeSingleLine(str, maxLen: 160) else { return nil }
            out.append(clean)
        }
        return out
    }

    private nonisolated static func parseSteps(_ raw: Any) -> [AssistantTaskStep]? {
        guard let arr = raw as? [Any], (1...12).contains(arr.count) else { return nil }
        var seen: Set<String> = []
        var out: [AssistantTaskStep] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let dict = item as? [String: Any],
                let id = dict["id"] as? String,
                stepIdRegex.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil,
                seen.insert(id).inserted,
                let rawLabel = dict["label"] as? String,
                let label = sanitizeSingleLine(rawLabel, maxLen: 80),
                let rawState = dict["state"] as? String,
                let state = AssistantTaskStepState(rawValue: rawState)
            else { return nil }
            out.append(AssistantTaskStep(id: id, label: label, state: state))
        }
        return out
    }

    private nonisolated static func sanitizeSingleLine(_ value: String, maxLen: Int) -> String? {
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = false
        for s in value.unicodeScalars {
            let v = s.value
            if isBidiControl(v) { continue }
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029 || s.properties.isWhitespace {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            } else {
                scalars.append(s)
                lastWasSpace = false
            }
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespaces)
        let count = cleaned.unicodeScalars.count
        guard (1...maxLen).contains(count) else { return nil }
        return cleaned
    }

    private nonisolated static func sanitizeMultiline(_ value: String, maxLen: Int) -> String? {
        let normalized = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        for s in normalized.unicodeScalars {
            let v = s.value
            if isBidiControl(v) { continue }
            if (v <= 0x08) || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F) || (v >= 0x7F && v <= 0x9F) {
                continue
            }
            scalars.append(s)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        let count = cleaned.unicodeScalars.count
        guard (1...maxLen).contains(count) else { return nil }
        return cleaned
    }

    private nonisolated static func isBidiControl(_ v: UInt32) -> Bool {
        v == 0x061C || v == 0x200E || v == 0x200F || (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069)
    }
}
