import Foundation

/// Strict, depth-bounded JSON value tree that preserves booleans, exact integers, arrays, and objects.
enum AskJSONValue: Sendable, Equatable {
    case object([String: AskJSONValue])
    case array([AskJSONValue])
    case string(String)
    case integer(Int)
    case double(Double)
    case bool(Bool)
    case null

    /// Valid `ask` v1 payloads are at most depth 4; capping at 16 rejects pathological nesting without stack overflow.
    nonisolated static let maxNestingDepth = 16

    nonisolated static func parse(_ data: Data) -> AskJSONValue? {
        guard String(data: data, encoding: .utf8) != nil,
            let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return nil }
        return convert(raw, depth: 0)
    }

    private nonisolated static func convert(_ raw: Any, depth: Int) -> AskJSONValue? {
        guard depth <= maxNestingDepth else { return nil }
        if raw is NSNull {
            return .null
        }
        if let string = raw as? String {
            return .string(string)
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleVal = number.doubleValue
            if let exact = Int(exactly: doubleVal) {
                return .integer(exact)
            }
            return .double(doubleVal)
        }
        if let array = raw as? [Any] {
            var out: [AskJSONValue] = []
            out.reserveCapacity(array.count)
            for item in array {
                guard let converted = convert(item, depth: depth + 1) else { return nil }
                out.append(converted)
            }
            return .array(out)
        }
        if let dict = raw as? [String: Any] {
            var out: [String: AskJSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = convert(v, depth: depth + 1) else { return nil }
                out[k] = converted
            }
            return .object(out)
        }
        return nil
    }

    nonisolated var objectValue: [String: AskJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    nonisolated var arrayValue: [AskJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    nonisolated var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    nonisolated var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// Exact integer value matching JS `Number.isInteger` (never accepts booleans, fractions, or out-of-range doubles).
    nonisolated var strictInt: Int? {
        switch self {
        case .integer(let value): return value
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }

    nonisolated var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

/// Plain-text sanitization per `webxdc-native` Core Spec section 5.
enum AskTextSanitizer {
    nonisolated static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        WebxdcTextSanitizer.isBidiControl(scalar)
    }

    nonisolated static func isDisallowedControl(_ scalar: Unicode.Scalar, multiline: Bool) -> Bool {
        WebxdcTextSanitizer.isDisallowedControl(scalar, multiline: multiline, stripLineSeparators: false)
    }

    /// Strips Unicode `Cc` (keeping `\n` when `multiline` is true) and bidi marks, keeps ZWJ and variation selectors,
    /// trims ECMAScript whitespace, and enforces `1...maxCodePoints` in Unicode scalar count.
    nonisolated static func sanitize(_ value: String, maxCodePoints: Int, multiline: Bool = false) -> String? {
        WebxdcTextSanitizer.sanitize(
            value, minCodePoints: 1, maxCodePoints: maxCodePoints, multiline: multiline,
            stripLineSeparators: false)
    }
}

enum AskCardState: String, Sendable, Equatable {
    case open
    case answered
    case cancelled
    case expired

    nonisolated var isTerminal: Bool { self != .open }
}

enum AskKind: String, Sendable, Equatable {
    case question
    case approval
}

enum AskSelection: String, Sendable, Equatable {
    case single
    case multiple
}

enum AskOptionStyle: String, Sendable, Equatable {
    case `default`
    case primary
    case destructive
}

struct AskOption: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let description: String?
    let style: AskOptionStyle
}

struct AskAnswer: Sendable, Equatable {
    let options: [String]
    let text: String?
}

struct AskBatchQuestion: Sendable, Equatable, Identifiable {
    let id: String
    let title: String?
    let prompt: String
    let details: String?
    let selection: AskSelection
    let options: [AskOption]
    let allowFreeText: Bool
}

struct AskBatchAnswer: Sendable, Equatable, Identifiable {
    let id: String
    let options: [String]
    let text: String?
}

struct AskSnapshot: Sendable, Equatable {
    let v: Int
    let seq: Int
    let state: AskCardState
    let kind: AskKind
    let title: String?
    let prompt: String
    let details: String?
    let selection: AskSelection
    let options: [AskOption]
    let allowFreeText: Bool
    let answer: AskAnswer?
    let questions: [AskBatchQuestion]?
    let answers: [AskBatchAnswer]?

    nonisolated var isBatch: Bool { questions != nil }

    nonisolated init(
        v: Int,
        seq: Int,
        state: AskCardState,
        kind: AskKind,
        title: String?,
        prompt: String = "",
        details: String? = nil,
        selection: AskSelection = .single,
        options: [AskOption] = [],
        allowFreeText: Bool = false,
        answer: AskAnswer? = nil,
        questions: [AskBatchQuestion]? = nil,
        answers: [AskBatchAnswer]? = nil
    ) {
        self.v = v
        self.seq = seq
        self.state = state
        self.kind = kind
        self.title = title
        self.prompt = prompt
        self.details = details
        self.selection = selection
        self.options = options
        self.allowFreeText = allowFreeText
        self.answer = answer
        self.questions = questions
        self.answers = answers
    }
}

enum AskPendingAction: Sendable, Equatable {
    case answer(options: [String], text: String?, seq: Int? = nil)
    case batchAnswer(seq: Int, answers: [AskBatchAnswer])
    case dismiss
}

struct AskReducedState: Sendable, Equatable {
    var snapshot: AskSnapshot?
    var pendingAction: AskPendingAction?

    nonisolated static let empty = AskReducedState(snapshot: nil, pendingAction: nil)
}

/// In-progress user edits for an open card, bound to a specific snapshot `seq` so revisions don't inherit stale answers.
struct AskDraft: Sendable, Equatable {
    var seq: Int
    var selectedOptions: Set<String> = []
    var freeText: String = ""
    var currentPage: Int = 0
    var batchOptions: [String: Set<String>] = [:]
    var batchTexts: [String: String] = [:]
}

/// Pure reducer and wire encoder for `webxdc-native` profile `ask` v1.
enum AskReducer {
    nonisolated static let version = 1
    nonisolated static let maxUpdateBytes = 8_192
    nonisolated static let maxOptions = 8
    nonisolated static let minBatchQuestions = 2
    nonisolated static let maxBatchQuestions = 4
    nonisolated static let maxTitleCodePoints = 80
    nonisolated static let maxPromptCodePoints = 500
    nonisolated static let maxDetailsCodePoints = 4_000
    nonisolated static let maxOptionLabelCodePoints = 60
    nonisolated static let maxOptionDescriptionCodePoints = 120
    nonisolated static let maxAnswerTextCodePoints = 500
    nonisolated static let maxBatchAnswerTextCodePoints = 200

    /// Returns true when `details` is long enough to start collapsed (more than 4 lines or > 180 characters).
    nonisolated static func isDetailsCollapsible(_ text: String) -> Bool {
        if text.count > 180 { return true }
        var newlineCount = 0
        for scalar in text.unicodeScalars where scalar == "\n" {
            newlineCount += 1
            if newlineCount >= 4 { return true }
        }
        return false
    }

    /// ASCII matching `^[A-Za-z0-9_-]{1,32}$`.
    nonisolated static func isValidId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...32).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95 || b == 45
        }
    }

    nonisolated static func decodeAndReduce(json: String) -> AskReducedState {
        decodeAndReduceIncremental(json: json, initial: .empty, lastSerial: 0).state
    }

    nonisolated static func decodeAndReduceIncremental(
        json: String, initial: AskReducedState, lastSerial: Int
    ) -> (state: AskReducedState, lastSerial: Int) {
        guard let data = json.data(using: .utf8),
            String(data: data, encoding: .utf8) != nil,
            let rawUpdates = try? JSONSerialization.jsonObject(with: data, options: []) as? [Any]
        else { return (initial, lastSerial) }
        var maxSerial = lastSerial
        var parsedUpdates: [AskJSONValue] = []
        parsedUpdates.reserveCapacity(rawUpdates.count)
        for item in rawUpdates {
            guard let dict = item as? [String: Any] else { continue }
            if let num = dict["serial"] as? NSNumber,
                CFGetTypeID(num) != CFBooleanGetTypeID(),
                let serial = Int(exactly: num.doubleValue),
                serial > maxSerial
            {
                maxSerial = serial
            }
            if let itemData = try? JSONSerialization.data(withJSONObject: dict),
                let parsed = AskJSONValue.parse(itemData)
            {
                parsedUpdates.append(parsed)
            }
        }
        return (reduce(parsedUpdates, initial: initial), maxSerial)
    }

    nonisolated static func reduce(_ updates: [AskJSONValue], initial: AskReducedState = .empty) -> AskReducedState {
        var snapshot: AskSnapshot? = initial.snapshot
        var pendingAction: AskPendingAction? = initial.pendingAction

        for update in updates {
            guard let updateObject = update.objectValue,
                let payload = updateObject["payload"]?.objectValue
            else { continue }
            if let current = snapshot, current.state.isTerminal { break }

            if payload["action"]?.stringValue != nil {
                guard let current = snapshot, current.state == .open, pendingAction == nil else { continue }
                if let action = validateAction(payload, snapshot: current) {
                    pendingAction = action
                }
                continue
            }

            guard let candidate = validateSnapshot(payload) else { continue }
            if let current = snapshot, candidate.seq <= current.seq { continue }

            snapshot = candidate
            if candidate.state != .open {
                pendingAction = nil
            } else if let pending = pendingAction {
                pendingAction = revalidatePendingAction(pending, against: candidate)
            }
        }

        return AskReducedState(snapshot: snapshot, pendingAction: pendingAction)
    }

    nonisolated static func validateSnapshot(_ payload: [String: AskJSONValue]) -> AskSnapshot? {
        guard payload["v"]?.strictInt == version,
            let seq = payload["seq"]?.strictInt, seq >= 1,
            let stateRaw = payload["state"]?.stringValue,
            let state = AskCardState(rawValue: stateRaw)
        else { return nil }

        let kind: AskKind
        if let rawKind = payload["kind"], !rawKind.isNull {
            guard let s = rawKind.stringValue, let parsed = AskKind(rawValue: s) else { return nil }
            kind = parsed
        } else {
            kind = .question
        }

        guard let titleResult = parseOptionalText(payload["title"], maxCodePoints: maxTitleCodePoints, multiline: false)
        else { return nil }

        // Multi-question batch mode (2..4 questions, kind == .question only).
        if let rawQuestions = payload["questions"], !rawQuestions.isNull {
            guard kind == .question,
                isAbsent(payload["prompt"]),
                isAbsent(payload["details"]),
                isAbsent(payload["selection"]),
                isAbsent(payload["options"]),
                isAbsent(payload["allowFreeText"]),
                isAbsent(payload["answer"]),
                let rawArray = rawQuestions.arrayValue,
                (minBatchQuestions...maxBatchQuestions).contains(rawArray.count)
            else { return nil }

            var questions: [AskBatchQuestion] = []
            questions.reserveCapacity(rawArray.count)
            var seenQIds = Set<String>()
            for rawQValue in rawArray {
                guard let q = parseBatchQuestion(rawQValue, seenIds: &seenQIds) else { return nil }
                questions.append(q)
            }

            var answers: [AskBatchAnswer]?
            if state == .answered {
                guard let parsedAnswers = parseBatchAnswers(payload["answers"], questions: questions) else { return nil }
                answers = parsedAnswers
            } else if !isAbsent(payload["answers"]) {
                return nil
            }

            return AskSnapshot(
                v: version,
                seq: seq,
                state: state,
                kind: .question,
                title: titleResult,
                questions: questions,
                answers: answers
            )
        }

        // Single-question or approval mode.
        guard isAbsent(payload["answers"]) else { return nil }

        let selection: AskSelection
        if let rawSelection = payload["selection"], !rawSelection.isNull {
            guard let s = rawSelection.stringValue, let parsed = AskSelection(rawValue: s) else { return nil }
            selection = parsed
        } else {
            selection = .single
        }
        if kind == .approval && selection == .multiple { return nil }

        guard let promptRaw = payload["prompt"]?.stringValue,
            let prompt = AskTextSanitizer.sanitize(promptRaw, maxCodePoints: maxPromptCodePoints, multiline: true)
        else { return nil }

        guard
            let detailsResult = parseOptionalText(
                payload["details"], maxCodePoints: maxDetailsCodePoints, multiline: true)
        else { return nil }

        let allowFreeText: Bool
        if let rawAllow = payload["allowFreeText"], !rawAllow.isNull {
            guard let parsed = rawAllow.boolValue else { return nil }
            allowFreeText = parsed
        } else {
            allowFreeText = false
        }

        guard let parsedOpts = parseOptions(payload["options"]) else { return nil }

        var answer: AskAnswer?
        if state == .answered {
            guard let rawAnswer = payload["answer"]?.objectValue,
                let optionIds = parseOptionIds(rawAnswer["options"], validIds: parsedOpts.validIds, selection: selection),
                let text = parseOptionalText(
                    rawAnswer["text"], maxCodePoints: maxAnswerTextCodePoints, multiline: true),
                !optionIds.isEmpty || text != nil
            else { return nil }
            answer = AskAnswer(options: optionIds, text: text)
        } else if let rawAnswer = payload["answer"], !rawAnswer.isNull {
            return nil
        }

        return AskSnapshot(
            v: version,
            seq: seq,
            state: state,
            kind: kind,
            title: titleResult,
            prompt: prompt,
            details: detailsResult,
            selection: selection,
            options: parsedOpts.options,
            allowFreeText: allowFreeText,
            answer: answer
        )
    }

    nonisolated static func validateAction(
        _ payload: [String: AskJSONValue], snapshot: AskSnapshot
    ) -> AskPendingAction? {
        guard snapshot.state == .open,
            payload["v"]?.strictInt == version,
            let action = payload["action"]?.stringValue
        else { return nil }

        if action == "dismiss" {
            return .dismiss
        }
        guard action == "answer" else { return nil }

        // Batch action requires matching seq and exact set of question answers.
        if let questions = snapshot.questions {
            guard payload["seq"]?.strictInt == snapshot.seq,
                isAbsent(payload["options"]),
                isAbsent(payload["text"]),
                let answers = parseBatchAnswers(payload["answers"], questions: questions)
            else { return nil }
            return .batchAnswer(seq: snapshot.seq, answers: answers)
        }

        // Single action.
        guard isAbsent(payload["answers"]) else { return nil }
        var boundSeq: Int?
        if let rawSeq = payload["seq"], !rawSeq.isNull {
            guard rawSeq.strictInt == snapshot.seq else { return nil }
            boundSeq = snapshot.seq
        }

        let validIds = Set(snapshot.options.map(\.id))
        guard let optionIds = parseOptionIds(payload["options"], validIds: validIds, selection: snapshot.selection),
            let text = parseOptionalText(payload["text"], maxCodePoints: maxAnswerTextCodePoints, multiline: true)
        else { return nil }

        if text != nil && !snapshot.allowFreeText { return nil }
        guard !optionIds.isEmpty || text != nil else { return nil }
        return .answer(options: optionIds, text: text, seq: boundSeq)
    }

    /// Re-validates an existing optimistic action against a newer open snapshot.
    nonisolated static func revalidatePendingAction(
        _ pending: AskPendingAction, against snapshot: AskSnapshot
    ) -> AskPendingAction? {
        guard snapshot.state == .open else { return nil }
        switch pending {
        case .dismiss:
            return .dismiss
        case .batchAnswer(let seq, _):
            // Any newer open snapshot has seq > pending.seq and invalidates batch pending answers.
            return seq == snapshot.seq ? pending : nil
        case .answer(let options, let text, let seq):
            if let seq, seq != snapshot.seq { return nil }
            var payload: [String: AskJSONValue] = [
                "v": .integer(version),
                "action": .string("answer"),
            ]
            if let seq {
                payload["seq"] = .integer(seq)
            }
            if !options.isEmpty {
                payload["options"] = .array(options.map(AskJSONValue.string))
            }
            if let text {
                payload["text"] = .string(text)
            }
            return validateAction(payload, snapshot: snapshot)
        }
    }

    /// Encodes a client-to-bot `"answer"` status update envelope, enforcing the 8,192 UTF-8 byte cap.
    nonisolated static func encodeAnswer(
        options: [String], text: String?, snapshot: AskSnapshot
    ) -> (action: AskPendingAction, json: String)? {
        let cleanedText: String?
        if let text {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cleanedText = nil
            } else {
                guard
                    let sanitized = AskTextSanitizer.sanitize(
                        text, maxCodePoints: maxAnswerTextCodePoints, multiline: true)
                else { return nil }
                cleanedText = sanitized
            }
        } else {
            cleanedText = nil
        }

        var payloadDict: [String: AskJSONValue] = [
            "v": .integer(version),
            "action": .string("answer"),
        ]
        if !options.isEmpty {
            payloadDict["options"] = .array(options.map(AskJSONValue.string))
        }
        if let cleanedText {
            payloadDict["text"] = .string(cleanedText)
        }
        guard let validated = validateAction(payloadDict, snapshot: snapshot),
            case .answer(let validOptions, let validText, _) = validated
        else { return nil }

        let wire = ActionEnvelope(
            payload: ActionPayload(
                v: version,
                seq: nil,
                action: "answer",
                options: validOptions.isEmpty ? nil : validOptions,
                text: validText,
                answers: nil
            ),
            summary: "Answered"
        )
        guard let json = encodeWire(wire) else { return nil }
        return (validated, json)
    }

    /// Encodes a client-to-bot batch `"answer"` status update envelope, enforcing the 8,192 UTF-8 byte cap.
    nonisolated static func encodeBatchAnswer(
        answers: [AskBatchAnswer], snapshot: AskSnapshot
    ) -> (action: AskPendingAction, json: String)? {
        guard snapshot.isBatch else { return nil }

        var rawItems: [AskJSONValue] = []
        rawItems.reserveCapacity(answers.count)
        for item in answers {
            var dict: [String: AskJSONValue] = ["id": .string(item.id)]
            if !item.options.isEmpty {
                dict["options"] = .array(item.options.map(AskJSONValue.string))
            }
            if let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard
                    let sanitized = AskTextSanitizer.sanitize(
                        text, maxCodePoints: maxBatchAnswerTextCodePoints, multiline: true)
                else { return nil }
                dict["text"] = .string(sanitized)
            }
            rawItems.append(.object(dict))
        }

        let payloadDict: [String: AskJSONValue] = [
            "v": .integer(version),
            "seq": .integer(snapshot.seq),
            "action": .string("answer"),
            "answers": .array(rawItems),
        ]

        guard let validated = validateAction(payloadDict, snapshot: snapshot),
            case .batchAnswer(let validSeq, let validAnswers) = validated
        else { return nil }

        let wireAnswers = validAnswers.map { item in
            BatchAnswerWire(
                id: item.id,
                options: item.options.isEmpty ? nil : item.options,
                text: item.text
            )
        }
        let wire = ActionEnvelope(
            payload: ActionPayload(
                v: version,
                seq: validSeq,
                action: "answer",
                options: nil,
                text: nil,
                answers: wireAnswers
            ),
            summary: "Answered"
        )
        guard let json = encodeWire(wire) else { return nil }
        return (validated, json)
    }

    /// Encodes a client-to-bot `"dismiss"` status update envelope.
    nonisolated static func encodeDismiss(snapshot: AskSnapshot) -> (action: AskPendingAction, json: String)? {
        guard snapshot.state == .open else { return nil }
        let wire = ActionEnvelope(
            payload: ActionPayload(v: version, seq: nil, action: "dismiss", options: nil, text: nil, answers: nil),
            summary: "Dismissed"
        )
        guard let json = encodeWire(wire) else { return nil }
        return (.dismiss, json)
    }

    // MARK: - Private helpers

    private struct BatchAnswerWire: Encodable {
        let id: String
        let options: [String]?
        let text: String?
    }

    private struct ActionPayload: Encodable {
        let v: Int
        let seq: Int?
        let action: String
        let options: [String]?
        let text: String?
        let answers: [BatchAnswerWire]?
    }

    private struct ActionEnvelope: Encodable {
        let payload: ActionPayload
        let summary: String
    }

    private nonisolated static func isAbsent(_ value: AskJSONValue?) -> Bool {
        guard let value else { return true }
        return value.isNull
    }

    private nonisolated static func parseOptions(_ value: AskJSONValue?) -> (options: [AskOption], validIds: Set<String>)? {
        guard let rawOptions = value?.arrayValue,
            (1...maxOptions).contains(rawOptions.count)
        else { return nil }

        var options: [AskOption] = []
        options.reserveCapacity(rawOptions.count)
        var validIds = Set<String>()
        for rawOptValue in rawOptions {
            guard let rawOpt = rawOptValue.objectValue,
                let id = rawOpt["id"]?.stringValue, isValidId(id), validIds.insert(id).inserted,
                let labelRaw = rawOpt["label"]?.stringValue,
                let label = AskTextSanitizer.sanitize(
                    labelRaw, maxCodePoints: maxOptionLabelCodePoints, multiline: false),
                let descResult = parseOptionalText(
                    rawOpt["description"], maxCodePoints: maxOptionDescriptionCodePoints, multiline: false)
            else { return nil }

            let style: AskOptionStyle
            if let rawStyle = rawOpt["style"], !rawStyle.isNull {
                guard let s = rawStyle.stringValue, let parsed = AskOptionStyle(rawValue: s) else { return nil }
                style = parsed
            } else {
                style = .default
            }

            options.append(AskOption(id: id, label: label, description: descResult, style: style))
        }
        return (options, validIds)
    }

    private nonisolated static func parseBatchQuestion(
        _ value: AskJSONValue, seenIds: inout Set<String>
    ) -> AskBatchQuestion? {
        guard let rawQ = value.objectValue,
            let id = rawQ["id"]?.stringValue, isValidId(id), seenIds.insert(id).inserted,
            let titleResult = parseOptionalText(rawQ["title"], maxCodePoints: maxTitleCodePoints, multiline: false),
            let promptRaw = rawQ["prompt"]?.stringValue,
            let prompt = AskTextSanitizer.sanitize(promptRaw, maxCodePoints: maxPromptCodePoints, multiline: true),
            let detailsResult = parseOptionalText(rawQ["details"], maxCodePoints: maxDetailsCodePoints, multiline: true),
            let parsedOpts = parseOptions(rawQ["options"])
        else { return nil }

        let selection: AskSelection
        if let rawSel = rawQ["selection"], !rawSel.isNull {
            guard let s = rawSel.stringValue, let parsed = AskSelection(rawValue: s) else { return nil }
            selection = parsed
        } else {
            selection = .single
        }

        let allowFreeText: Bool
        if let rawAllow = rawQ["allowFreeText"], !rawAllow.isNull {
            guard let parsed = rawAllow.boolValue else { return nil }
            allowFreeText = parsed
        } else {
            allowFreeText = false
        }

        return AskBatchQuestion(
            id: id,
            title: titleResult,
            prompt: prompt,
            details: detailsResult,
            selection: selection,
            options: parsedOpts.options,
            allowFreeText: allowFreeText
        )
    }

    private nonisolated static func parseBatchAnswers(
        _ value: AskJSONValue?, questions: [AskBatchQuestion]
    ) -> [AskBatchAnswer]? {
        guard let rawAnswers = value?.arrayValue, rawAnswers.count == questions.count else { return nil }
        let byId = Dictionary(uniqueKeysWithValues: questions.map { ($0.id, $0) })
        var seen = Set<String>()
        var out: [AskBatchAnswer] = []
        out.reserveCapacity(rawAnswers.count)

        for rawItemValue in rawAnswers {
            guard let rawItem = rawItemValue.objectValue,
                let id = rawItem["id"]?.stringValue,
                let question = byId[id],
                seen.insert(id).inserted
            else { return nil }

            let validIds = Set(question.options.map(\.id))
            guard
                let optionIds = parseOptionIds(rawItem["options"], validIds: validIds, selection: question.selection),
                let text = parseOptionalText(
                    rawItem["text"], maxCodePoints: maxBatchAnswerTextCodePoints, multiline: true)
            else { return nil }

            if text != nil && !question.allowFreeText { return nil }
            guard !optionIds.isEmpty || text != nil else { return nil }
            out.append(AskBatchAnswer(id: id, options: optionIds, text: text))
        }

        return seen.count == questions.count ? out : nil
    }

    private nonisolated static func encodeWire(_ envelope: ActionEnvelope) -> String? {
        guard let data = try? JSONEncoder().encode(envelope),
            data.count <= maxUpdateBytes,
            let json = String(data: data, encoding: .utf8)
        else { return nil }
        return json
    }

    /// Returns `nil` when invalid, `.some(nil)` when absent/null, or `.some(sanitized)` when valid.
    private nonisolated static func parseOptionalText(
        _ value: AskJSONValue?, maxCodePoints: Int, multiline: Bool
    ) -> String?? {
        guard let value, !value.isNull else { return .some(nil) }
        guard let raw = value.stringValue,
            let sanitized = AskTextSanitizer.sanitize(raw, maxCodePoints: maxCodePoints, multiline: multiline)
        else { return nil }
        return .some(sanitized)
    }

    private nonisolated static func parseOptionIds(
        _ value: AskJSONValue?, validIds: Set<String>, selection: AskSelection
    ) -> [String]? {
        guard let value, !value.isNull else { return [] }
        guard let raw = value.arrayValue, (1...maxOptions).contains(raw.count) else { return nil }
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(raw.count)
        for item in raw {
            guard let id = item.stringValue, isValidId(id), validIds.contains(id), seen.insert(id).inserted else {
                return nil
            }
            out.append(id)
        }
        if selection == .single && out.count > 1 { return nil }
        return out
    }
}
