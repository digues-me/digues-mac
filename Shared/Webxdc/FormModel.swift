import Foundation

enum FormState: String, Sendable, Equatable {
    case open
    case submitted
    case cancelled
    case expired

    nonisolated var isTerminal: Bool { self != .open }
}

enum FormTextInputHint: String, Sendable, Equatable {
    case email
    case url
    case phone
}

enum FormChoiceSelection: String, Sendable, Equatable {
    case single
    case multiple
}

struct FormChoiceOption: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let description: String?
}

enum FormFieldKind: Sendable, Equatable {
    case text(multiline: Bool, maxLength: Int, inputHint: FormTextInputHint?, defaultValue: String?)
    case number(min: Double?, max: Double?, step: Double?, defaultValue: Double?)
    case toggle(defaultValue: Bool)
    case choice(options: [FormChoiceOption], selection: FormChoiceSelection, defaultValue: [String]?)
    case date(withTime: Bool, min: String?, max: String?, defaultValue: String?)
}

struct FormField: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let hint: String?
    let required: Bool
    let error: String?
    let kind: FormFieldKind
}

enum FormValue: Sendable, Equatable {
    case text(String)
    case number(Double)
    case toggle(Bool)
    case choice([String])
    case date(String)

    nonisolated var jsonValue: Any {
        switch self {
        case .text(let s), .date(let s): s
        case .number(let n): n
        case .toggle(let b): b
        case .choice(let arr): arr
        }
    }

    nonisolated var displayText: String {
        switch self {
        case .text(let s), .date(let s): s
        case .number(let n):
            n.isFinite && n.rounded() == n && abs(n) < Double(Int64.max) ? String(Int64(n)) : String(n)
        case .toggle(let b):
            b ? String(localized: "Yes") : String(localized: "No")
        case .choice(let arr):
            arr.joined(separator: ", ")
        }
    }
}

struct FormSnapshot: Sendable, Equatable {
    let seq: Int
    let state: FormState
    let title: String?
    let prompt: String?
    let fields: [FormField]
    let submitLabel: String?
    let error: String?
    let values: [String: FormValue]?
    let expiresAt: Int?

    nonisolated var hasAnyError: Bool {
        error != nil || fields.contains { $0.error != nil }
    }
}

enum FormAction: Sendable, Equatable {
    case submit(baseSeq: Int?, values: [String: FormValue])
    case dismiss(baseSeq: Int?)

    nonisolated var baseSeq: Int? {
        switch self {
        case .submit(let baseSeq, _), .dismiss(let baseSeq): baseSeq
        }
    }
}

struct FormReducedState: Sendable, Equatable {
    let snapshot: FormSnapshot?
    let pendingAction: FormAction?

    nonisolated static let empty = FormReducedState(snapshot: nil, pendingAction: nil)
}

enum FormModel {
    nonisolated static let maxFields = 6
    nonisolated static let maxTotalTextLength = 1_000
    nonisolated static let maxNumberAbs = 9_007_199_254_740_991.0

    private nonisolated static func isValidId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...32).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95 || b == 45
        }
    }

    private nonisolated static func asBool(_ value: Any?) -> Bool? {
        guard let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private nonisolated static func asInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        guard d.isFinite, d == floor(d), abs(d) <= maxNumberAbs else { return nil }
        return Int(d)
    }

    private nonisolated static func asDouble(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        guard d.isFinite, abs(d) <= maxNumberAbs else { return nil }
        return d == 0 ? 0 : d
    }

    private nonisolated static func isAbsent(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    private nonisolated static func matchesStep(_ value: Double, step: Double, base: Double) -> Bool {
        let ratio = (value - base) / step
        let rounded = ratio.rounded()
        return abs(ratio - rounded) <= 1e-9 * max(1, abs(ratio))
    }

    nonisolated static func isValidDate(_ value: String, withTime: Bool) -> Bool {
        let expectedLen = withTime ? 16 : 10
        let bytes = Array(value.utf8)
        guard bytes.count == expectedLen else { return false }
        func digitPair(_ i: Int) -> Int? {
            let a = bytes[i], b = bytes[i + 1]
            guard (48...57).contains(a), (48...57).contains(b) else { return nil }
            return Int(a - 48) * 10 + Int(b - 48)
        }
        guard bytes[4] == 45, bytes[7] == 45,
            let y1 = digitPair(0), let y2 = digitPair(2),
            let month = digitPair(5), (1...12).contains(month),
            let day = digitPair(8)
        else { return false }
        let year = y1 * 100 + y2
        guard (1...9999).contains(year) else { return false }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard (1...maxDay).contains(day) else { return false }
        if withTime {
            guard bytes[10] == 84, bytes[13] == 58,
                let hour = digitPair(11), (0...23).contains(hour),
                let minute = digitPair(14), (0...59).contains(minute)
            else { return false }
        }
        return true
    }

    nonisolated static func parseSnapshot(_ payload: [String: Any]) -> FormSnapshot? {
        guard asInt(payload["v"]) == 1, isAbsent(payload["action"]),
            let seq = asInt(payload["seq"]), seq >= 1,
            let rawState = payload["state"] as? String,
            let state = FormState(rawValue: rawState)
        else { return nil }

        var title: String?
        if !isAbsent(payload["title"]) {
            guard let raw = payload["title"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 80)
            else { return nil }
            title = cleaned
        }

        var prompt: String?
        if !isAbsent(payload["prompt"]) {
            guard let raw = payload["prompt"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 500, multiline: true)
            else { return nil }
            prompt = cleaned
        }
        guard title != nil || prompt != nil else { return nil }

        guard let rawFields = payload["fields"] as? [[String: Any]],
            (1...maxFields).contains(rawFields.count)
        else { return nil }

        var seenIds = Set<String>()
        var fields: [FormField] = []
        var totalTextLen = 0
        for raw in rawFields {
            guard let field = parseField(raw, allowError: state == .open),
                seenIds.insert(field.id).inserted
            else { return nil }
            if case .text(_, let maxLen, _, _) = field.kind {
                totalTextLen += maxLen
            }
            fields.append(field)
        }
        guard totalTextLen <= maxTotalTextLength else { return nil }

        var submitLabel: String?
        if !isAbsent(payload["submitLabel"]) {
            guard let raw = payload["submitLabel"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 30)
            else { return nil }
            submitLabel = cleaned
        }

        var error: String?
        if !isAbsent(payload["error"]) {
            guard state == .open,
                let raw = payload["error"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 200)
            else { return nil }
            error = cleaned
        }

        var expiresAt: Int?
        if !isAbsent(payload["expiresAt"]) {
            guard let exp = asInt(payload["expiresAt"]), exp >= 1 else { return nil }
            expiresAt = exp
        }

        var values: [String: FormValue]?
        if state == .submitted {
            guard let rawValues = payload["values"] as? [String: Any],
                let validated = validateValues(rawValues, against: fields)
            else { return nil }
            values = validated
        } else if !isAbsent(payload["values"]) {
            return nil
        }

        return FormSnapshot(
            seq: seq,
            state: state,
            title: title,
            prompt: prompt,
            fields: fields,
            submitLabel: submitLabel,
            error: error,
            values: values,
            expiresAt: expiresAt
        )
    }

    private nonisolated static func parseField(_ raw: [String: Any], allowError: Bool) -> FormField? {
        guard let id = raw["id"] as? String, isValidId(id),
            let rawLabel = raw["label"] as? String,
            let label = WebxdcTextSanitizer.sanitize(rawLabel, maxCodePoints: 60),
            let kindName = raw["kind"] as? String
        else { return nil }

        var hint: String?
        if !isAbsent(raw["hint"]) {
            guard let rawHint = raw["hint"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(rawHint, maxCodePoints: 120)
            else { return nil }
            hint = cleaned
        }

        var required = false
        if !isAbsent(raw["required"]) {
            guard let b = asBool(raw["required"]) else { return nil }
            required = b
        }

        var error: String?
        if !isAbsent(raw["error"]) {
            guard allowError,
                let rawErr = raw["error"] as? String,
                let cleaned = WebxdcTextSanitizer.sanitize(rawErr, maxCodePoints: 120)
            else { return nil }
            error = cleaned
        }

        let kind: FormFieldKind
        switch kindName {
        case "text":
            var multiline = false
            if !isAbsent(raw["multiline"]) {
                guard let b = asBool(raw["multiline"]) else { return nil }
                multiline = b
            }
            var maxLength = 200
            if !isAbsent(raw["maxLength"]) {
                guard let n = asInt(raw["maxLength"]), (1...500).contains(n) else { return nil }
                maxLength = n
            }
            var inputHint: FormTextInputHint?
            if !isAbsent(raw["inputHint"]) {
                guard !multiline, let s = raw["inputHint"] as? String,
                    let h = FormTextInputHint(rawValue: s)
                else { return nil }
                inputHint = h
            }
            var def: String?
            if !isAbsent(raw["default"]) {
                guard let s = raw["default"] as? String,
                    let cleaned = WebxdcTextSanitizer.sanitize(s, maxCodePoints: maxLength, multiline: multiline)
                else { return nil }
                def = cleaned
            }
            kind = .text(multiline: multiline, maxLength: maxLength, inputHint: inputHint, defaultValue: def)

        case "number":
            var minVal: Double?
            if !isAbsent(raw["min"]) {
                guard let n = asDouble(raw["min"]) else { return nil }
                minVal = n
            }
            var maxVal: Double?
            if !isAbsent(raw["max"]) {
                guard let n = asDouble(raw["max"]) else { return nil }
                maxVal = n
            }
            if let minVal, let maxVal, minVal > maxVal { return nil }
            var step: Double?
            if !isAbsent(raw["step"]) {
                guard let n = asDouble(raw["step"]), n > 0 else { return nil }
                step = n
            }
            var def: Double?
            if !isAbsent(raw["default"]) {
                guard let n = asDouble(raw["default"]) else { return nil }
                if let minVal, n < minVal { return nil }
                if let maxVal, n > maxVal { return nil }
                if let step, !matchesStep(n, step: step, base: minVal ?? 0) { return nil }
                def = n
            }
            kind = .number(min: minVal, max: maxVal, step: step, defaultValue: def)

        case "toggle":
            var def = false
            if !isAbsent(raw["default"]) {
                guard let b = asBool(raw["default"]) else { return nil }
                def = b
            }
            kind = .toggle(defaultValue: def)

        case "choice":
            guard let rawOpts = raw["options"] as? [[String: Any]], (1...12).contains(rawOpts.count) else {
                return nil
            }
            var optIds = Set<String>()
            var options: [FormChoiceOption] = []
            for ro in rawOpts {
                guard let oid = ro["id"] as? String, isValidId(oid), optIds.insert(oid).inserted,
                    let oLabelRaw = ro["label"] as? String,
                    let oLabel = WebxdcTextSanitizer.sanitize(oLabelRaw, maxCodePoints: 60)
                else { return nil }
                var desc: String?
                if !isAbsent(ro["description"]) {
                    guard let dRaw = ro["description"] as? String,
                        let dClean = WebxdcTextSanitizer.sanitize(dRaw, maxCodePoints: 120)
                    else { return nil }
                    desc = dClean
                }
                options.append(FormChoiceOption(id: oid, label: oLabel, description: desc))
            }
            var selection: FormChoiceSelection = .single
            if !isAbsent(raw["selection"]) {
                guard let s = raw["selection"] as? String, let parsed = FormChoiceSelection(rawValue: s) else {
                    return nil
                }
                selection = parsed
            }
            var def: [String]?
            if !isAbsent(raw["default"]) {
                guard let arr = raw["default"] as? [String], !arr.isEmpty,
                    selection == .multiple || arr.count == 1,
                    Set(arr).count == arr.count,
                    arr.allSatisfy({ optIds.contains($0) })
                else { return nil }
                def = arr
            }
            kind = .choice(options: options, selection: selection, defaultValue: def)

        case "date":
            var withTime = false
            if !isAbsent(raw["withTime"]) {
                guard let b = asBool(raw["withTime"]) else { return nil }
                withTime = b
            }
            var minD: String?
            if !isAbsent(raw["min"]) {
                guard let s = raw["min"] as? String, isValidDate(s, withTime: withTime) else { return nil }
                minD = s
            }
            var maxD: String?
            if !isAbsent(raw["max"]) {
                guard let s = raw["max"] as? String, isValidDate(s, withTime: withTime) else { return nil }
                maxD = s
            }
            if let minD, let maxD, minD > maxD { return nil }
            var def: String?
            if !isAbsent(raw["default"]) {
                guard let s = raw["default"] as? String, isValidDate(s, withTime: withTime) else { return nil }
                if let minD, s < minD { return nil }
                if let maxD, s > maxD { return nil }
                def = s
            }
            kind = .date(withTime: withTime, min: minD, max: maxD, defaultValue: def)

        default:
            return nil
        }

        return FormField(id: id, label: label, hint: hint, required: required, error: error, kind: kind)
    }

    nonisolated static func validateValues(_ rawValues: [String: Any], against fields: [FormField]) -> [String: FormValue]? {
        let byId = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
        for key in rawValues.keys where byId[key] == nil {
            return nil
        }

        var out: [String: FormValue] = [:]
        for field in fields {
            let raw = rawValues[field.id]
            switch field.kind {
            case .toggle:
                guard let b = asBool(raw) else { return nil }
                if field.required, !b { return nil }
                out[field.id] = .toggle(b)

            case .text(let multiline, let maxLength, _, _):
                if isAbsent(raw) {
                    if field.required { return nil }
                    continue
                }
                guard let s = raw as? String,
                    let cleaned = WebxdcTextSanitizer.sanitize(s, maxCodePoints: maxLength, multiline: multiline)
                else { return nil }
                out[field.id] = .text(cleaned)

            case .number(let minVal, let maxVal, let step, _):
                if isAbsent(raw) {
                    if field.required { return nil }
                    continue
                }
                guard let n = asDouble(raw) else { return nil }
                if let minVal, n < minVal { return nil }
                if let maxVal, n > maxVal { return nil }
                if let step, !matchesStep(n, step: step, base: minVal ?? 0) { return nil }
                out[field.id] = .number(n)

            case .choice(let options, let selection, _):
                if isAbsent(raw) {
                    if field.required { return nil }
                    continue
                }
                let optIds = Set(options.map(\.id))
                guard let arr = raw as? [String], !arr.isEmpty,
                    selection == .multiple || arr.count == 1,
                    Set(arr).count == arr.count,
                    arr.allSatisfy({ optIds.contains($0) })
                else { return nil }
                out[field.id] = .choice(arr)

            case .date(let withTime, let minD, let maxD, _):
                if isAbsent(raw) {
                    if field.required { return nil }
                    continue
                }
                guard let s = raw as? String, isValidDate(s, withTime: withTime) else { return nil }
                if let minD, s < minD { return nil }
                if let maxD, s > maxD { return nil }
                out[field.id] = .date(s)
            }
        }
        return out
    }

    nonisolated static func parseAction(_ payload: [String: Any], fields: [FormField]) -> FormAction? {
        guard asInt(payload["v"]) == 1, isAbsent(payload["seq"]),
            let action = payload["action"] as? String
        else { return nil }

        var baseSeq: Int?
        if !isAbsent(payload["baseSeq"]) {
            guard let b = asInt(payload["baseSeq"]), b >= 1 else { return nil }
            baseSeq = b
        }

        switch action {
        case "dismiss":
            guard isAbsent(payload["values"]) else { return nil }
            return .dismiss(baseSeq: baseSeq)
        case "submit":
            guard let rawValues = payload["values"] as? [String: Any],
                let values = validateValues(rawValues, against: fields)
            else { return nil }
            return .submit(baseSeq: baseSeq, values: values)
        default:
            return nil
        }
    }

    nonisolated static func reduce(
        _ updates: [[String: Any]],
        initial: FormReducedState = .empty
    ) -> FormReducedState {
        var snapshot = initial.snapshot
        var pendingAction = initial.pendingAction

        for update in updates {
            guard let payload = update["payload"] as? [String: Any], asInt(payload["v"]) == 1 else { continue }
            if let snapshot, snapshot.state.isTerminal { continue }

            if !isAbsent(payload["seq"]) {
                guard let next = parseSnapshot(payload) else { continue }
                if let snapshot, next.seq <= snapshot.seq { continue }
                snapshot = next
                if next.state.isTerminal || next.hasAnyError {
                    pendingAction = nil
                } else if let pending = pendingAction {
                    if let baseSeq = pending.baseSeq, baseSeq != next.seq {
                        pendingAction = nil
                    } else if case .submit(_, let values) = pending {
                        let raw = values.mapValues(\.jsonValue)
                        if validateValues(raw, against: next.fields) == nil {
                            pendingAction = nil
                        }
                    }
                }
                continue
            }

            if !isAbsent(payload["action"]) {
                guard let snapshot, snapshot.state == .open, pendingAction == nil,
                    let action = parseAction(payload, fields: snapshot.fields)
                else { continue }
                if let baseSeq = action.baseSeq, baseSeq != snapshot.seq { continue }
                pendingAction = action
            }
        }

        return FormReducedState(snapshot: snapshot, pendingAction: pendingAction)
    }

    nonisolated static func actionEnvelope(_ action: FormAction) -> (payload: [String: Any], summary: String) {
        switch action {
        case .submit(let baseSeq, let values):
            var payload: [String: Any] = [
                "v": 1,
                "action": "submit",
                "values": values.mapValues(\.jsonValue),
            ]
            if let baseSeq { payload["baseSeq"] = baseSeq }
            return (payload, "Sent")
        case .dismiss(let baseSeq):
            var payload: [String: Any] = [
                "v": 1,
                "action": "dismiss",
            ]
            if let baseSeq { payload["baseSeq"] = baseSeq }
            return (payload, "Dismissed")
        }
    }
}
