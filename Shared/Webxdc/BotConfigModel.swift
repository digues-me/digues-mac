import Foundation

struct BotConfigDocument: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let rev: String
    let editable: Bool
    let content: String
}

enum BotConfigRoutineScheduleSpec: Sendable, Equatable {
    case every(minutes: Int)
    case daily(days: String, hour: Int, minute: Int, tz: String)
}

struct BotConfigRoutine: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let schedule: String?
    let enabled: Bool
    let canRunNow: Bool
    let canEdit: Bool
    let canDelete: Bool
    let summary: String?
    let rev: String?
    let spec: BotConfigRoutineScheduleSpec?
    let nextRunAt: String?
    let lastRunAt: String?
    let lastStatus: String?
    let lastError: String?
    let failStreak: Int?
    let runs: Int?

    init(
        id: String,
        label: String,
        schedule: String?,
        enabled: Bool,
        canRunNow: Bool,
        canEdit: Bool = false,
        canDelete: Bool = false,
        summary: String? = nil,
        rev: String? = nil,
        spec: BotConfigRoutineScheduleSpec? = nil,
        nextRunAt: String? = nil,
        lastRunAt: String? = nil,
        lastStatus: String? = nil,
        lastError: String? = nil,
        failStreak: Int? = nil,
        runs: Int? = nil
    ) {
        self.id = id
        self.label = label
        self.schedule = schedule
        self.enabled = enabled
        self.canRunNow = canRunNow
        self.canEdit = canEdit
        self.canDelete = canDelete
        self.summary = summary
        self.rev = rev
        self.spec = spec
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.lastStatus = lastStatus
        self.lastError = lastError
        self.failStreak = failStreak
        self.runs = runs
    }
}

struct BotConfigRoutineDetail: Sendable, Equatable {
    let id: String
    let rev: String
    let prompt: String
    let editable: Bool
}

struct BotConfigPermission: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let grantedAt: String?
}

enum BotConfigSettingValue: Sendable, Equatable {
    case toggle(Bool)
    case select(value: String, options: [String], optionLabels: [String: String] = [:])
}

struct BotConfigSetting: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let value: BotConfigSettingValue
}

struct BotConfigCommand: Sendable, Equatable, Hashable, Identifiable {
    let name: String
    let description: String
    let args: String?
    let options: [String]

    var id: String { name.lowercased() }
}

enum BotConfigCardState: String, Sendable, Equatable {
    case open
    case closed
}

struct BotConfigSnapshot: Sendable, Equatable {
    let seq: Int
    let state: BotConfigCardState
    let title: String
    let isSubbot: Bool
    let notice: String?
    let documents: [BotConfigDocument]
    let routines: [BotConfigRoutine]
    let routineDetail: BotConfigRoutineDetail?
    let permissions: [BotConfigPermission]
    let settings: [BotConfigSetting]
    let commands: [BotConfigCommand]

    init(
        seq: Int,
        state: BotConfigCardState,
        title: String,
        isSubbot: Bool = false,
        notice: String?,
        documents: [BotConfigDocument],
        routines: [BotConfigRoutine],
        routineDetail: BotConfigRoutineDetail? = nil,
        permissions: [BotConfigPermission] = [],
        settings: [BotConfigSetting],
        commands: [BotConfigCommand] = []
    ) {
        self.seq = seq
        self.state = state
        self.title = title
        self.isSubbot = isSubbot
        self.notice = notice
        self.documents = documents
        self.routines = routines
        self.routineDetail = routineDetail
        self.permissions = permissions
        self.settings = settings
        self.commands = commands
    }
}

enum BotConfigEncodeError: Error, Equatable, Sendable {
    case staleState
    case payloadTooLarge
    case invalidValue
    case unsupported
}

enum BotConfigPendingAction: Sendable, Equatable {
    case updateDocument(seq: Int, id: String, baseRev: String, content: String)
    case toggleRoutine(seq: Int, id: String, enabled: Bool)
    case runRoutine(seq: Int, id: String)
    case openRoutine(seq: Int, id: String)
    case updateRoutine(
        seq: Int, id: String, baseRev: String, prompt: String?, spec: BotConfigRoutineScheduleSpec?)
    case deleteRoutine(seq: Int, id: String)
    case revokePermission(seq: Int, id: String)
    case setSettingBool(seq: Int, id: String, value: Bool)
    case setSettingString(seq: Int, id: String, value: String)
    case close(seq: Int)

    nonisolated var targetKey: String {
        switch self {
        case .updateDocument(_, let id, _, _): "doc:\(id)"
        case .toggleRoutine(_, let id, _), .updateRoutine(_, let id, _, _, _), .deleteRoutine(_, let id):
            "routine:\(id)"
        case .runRoutine(_, let id): "routine-run:\(id)"
        case .openRoutine(_, let id): "routine-detail:\(id)"
        case .revokePermission(_, let id): "perm:\(id)"
        case .setSettingBool(_, let id, _), .setSettingString(_, let id, _): "setting:\(id)"
        case .close: "card"
        }
    }

    nonisolated var isReadOnly: Bool {
        if case .openRoutine = self { return true }
        return false
    }
}

struct BotConfigReducedState: Sendable, Equatable {
    var snapshot: BotConfigSnapshot?
    var pendingAction: BotConfigPendingAction?

    nonisolated static let empty = BotConfigReducedState(snapshot: nil, pendingAction: nil)
}

enum BotConfigReducer {
    nonisolated static let version = 1
    nonisolated static let maxUpdateBytes = 8_192
    nonisolated static let maxDocuments = 8
    nonisolated static let maxRoutines = 12
    nonisolated static let maxSettings = 12
    nonisolated static let maxCommands = 20
    nonisolated static let maxCommandOptions = 16
    nonisolated static let maxPermissions = 20
    nonisolated static let maxDocContentCodePoints = 4_000
    nonisolated static let maxRoutinePromptCodePoints = 2_000

    nonisolated static func decodeAndReduce(json: String) -> BotConfigReducedState {
        decodeAndReduceIncremental(json: json, initial: .empty, lastSerial: 0).state
    }

    nonisolated static func decodeAndReduceIncremental(
        json: String, initial: BotConfigReducedState, lastSerial: Int
    ) -> (state: BotConfigReducedState, lastSerial: Int) {
        guard let data = json.data(using: .utf8),
            let array = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return (initial, lastSerial) }
        var maxSerial = lastSerial
        for item in array {
            if let obj = item as? [String: Any], let serial = strictInt(obj["serial"]), serial > maxSerial {
                maxSerial = serial
            }
        }
        return (reduce(array, initial: initial), maxSerial)
    }

    nonisolated static func reduce(
        _ updates: [Any], initial: BotConfigReducedState = .empty
    ) -> BotConfigReducedState {
        var snapshot: BotConfigSnapshot? = initial.snapshot
        var pendingAction: BotConfigPendingAction? = initial.pendingAction

        for item in updates {
            guard let obj = item as? [String: Any],
                let payload = obj["payload"] as? [String: Any]
            else { continue }
            if let current = snapshot, current.state == .closed { break }

            if payload["action"] is String {
                guard let current = snapshot, current.state == .open, pendingAction == nil else { continue }
                if let valid = validateAction(payload, snapshot: current) {
                    pendingAction = valid
                }
                continue
            }

            guard let candidate = parseSnapshot(payload) else { continue }
            if let current = snapshot, candidate.seq <= current.seq { continue }
            snapshot = candidate
            pendingAction = nil
        }

        return BotConfigReducedState(snapshot: snapshot, pendingAction: pendingAction)
    }

    nonisolated static func parseSnapshot(_ raw: [String: Any]) -> BotConfigSnapshot? {
        guard strictInt(raw["v"]) == version,
            let seq = strictInt(raw["seq"]), seq >= 1,
            let rawState = raw["state"] as? String,
            let state = BotConfigCardState(rawValue: rawState),
            let title = sanitize(raw["title"], min: 1, max: 80, multiline: false)
        else { return nil }

        let isSubbot: Bool
        if isAbsent(raw["subbot"]) {
            isSubbot = false
        } else if let b = strictBool(raw["subbot"]) {
            isSubbot = b
        } else {
            return nil
        }

        let notice: String?
        if isAbsent(raw["notice"]) {
            notice = nil
        } else {
            guard let clean = sanitize(raw["notice"], min: 1, max: 200, multiline: false) else { return nil }
            notice = clean
        }

        var documents: [BotConfigDocument] = []
        if !isAbsent(raw["documents"]) {
            guard let arr = raw["documents"] as? [Any], arr.count <= maxDocuments else { return nil }
            var seen: Set<String> = []
            for entry in arr {
                guard let d = entry as? [String: Any],
                    let id = d["id"] as? String, AskReducer.isValidId(id), seen.insert(id).inserted,
                    let name = sanitize(d["name"], min: 1, max: 60, multiline: false),
                    let rev = sanitize(d["rev"], min: 1, max: 32, multiline: false),
                    let content = sanitize(d["content"], min: 0, max: maxDocContentCodePoints, multiline: true)
                else { return nil }
                let editable: Bool
                if isAbsent(d["editable"]) {
                    editable = false
                } else if let b = strictBool(d["editable"]) {
                    editable = b
                } else {
                    return nil
                }
                documents.append(BotConfigDocument(id: id, name: name, rev: rev, editable: editable, content: content))
            }
        }

        var routines: [BotConfigRoutine] = []
        if !isAbsent(raw["routines"]) {
            guard let arr = raw["routines"] as? [Any], arr.count <= maxRoutines else { return nil }
            var seen: Set<String> = []
            for entry in arr {
                guard let r = entry as? [String: Any],
                    let id = r["id"] as? String, AskReducer.isValidId(id), seen.insert(id).inserted,
                    let label = sanitize(r["label"], min: 1, max: 60, multiline: false),
                    let enabled = strictBool(r["enabled"])
                else { return nil }
                let schedule: String?
                if isAbsent(r["schedule"]) {
                    schedule = nil
                } else {
                    guard let s = sanitize(r["schedule"], min: 1, max: 60, multiline: false) else { return nil }
                    schedule = s
                }
                let canRunNow: Bool
                if isAbsent(r["canRunNow"]) {
                    canRunNow = false
                } else if let b = strictBool(r["canRunNow"]) {
                    canRunNow = b
                } else {
                    return nil
                }
                let canEdit: Bool
                if isAbsent(r["canEdit"]) {
                    canEdit = false
                } else if let b = strictBool(r["canEdit"]) {
                    canEdit = b
                } else {
                    return nil
                }
                let canDelete: Bool
                if isAbsent(r["canDelete"]) {
                    canDelete = false
                } else if let b = strictBool(r["canDelete"]) {
                    canDelete = b
                } else {
                    return nil
                }
                let summary = isAbsent(r["summary"]) ? nil : sanitize(r["summary"], min: 1, max: 120, multiline: false)
                let rev = isAbsent(r["rev"]) ? nil : sanitize(r["rev"], min: 1, max: 32, multiline: false)
                let spec = isAbsent(r["spec"]) ? nil : parseScheduleSpec(r["spec"])
                let nextRunAt = isAbsent(r["nextRunAt"]) ? nil : sanitize(r["nextRunAt"], min: 1, max: 40, multiline: false)
                let lastRunAt = isAbsent(r["lastRunAt"]) ? nil : sanitize(r["lastRunAt"], min: 1, max: 40, multiline: false)
                let lastStatus: String?
                if isAbsent(r["lastStatus"]) {
                    lastStatus = nil
                } else if let st = r["lastStatus"] as? String,
                    ["ok", "no_reply", "error", "skipped_budget"].contains(st)
                {
                    lastStatus = st
                } else {
                    lastStatus = nil
                }
                let lastError = isAbsent(r["lastError"]) ? nil : sanitize(r["lastError"], min: 1, max: 160, multiline: false)
                let failStreak: Int? = isAbsent(r["failStreak"]) ? nil : strictInt(r["failStreak"]).flatMap { $0 >= 0 ? $0 : nil }
                let runs: Int? = isAbsent(r["runs"]) ? nil : strictInt(r["runs"]).flatMap { $0 >= 0 ? $0 : nil }
                routines.append(
                    BotConfigRoutine(
                        id: id, label: label, schedule: schedule, enabled: enabled, canRunNow: canRunNow,
                        canEdit: canEdit, canDelete: canDelete, summary: summary, rev: rev, spec: spec,
                        nextRunAt: nextRunAt, lastRunAt: lastRunAt, lastStatus: lastStatus,
                        lastError: lastError, failStreak: failStreak, runs: runs))
            }
        }

        var routineDetail: BotConfigRoutineDetail?
        if !isAbsent(raw["routineDetail"]), let d = raw["routineDetail"] as? [String: Any],
            let id = d["id"] as? String, AskReducer.isValidId(id),
            let rev = sanitize(d["rev"], min: 1, max: 32, multiline: false),
            let prompt = sanitize(d["prompt"], min: 0, max: maxRoutinePromptCodePoints, multiline: true),
            let editable = strictBool(d["editable"])
        {
            routineDetail = BotConfigRoutineDetail(id: id, rev: rev, prompt: prompt, editable: editable)
        }

        var permissions: [BotConfigPermission] = []
        if !isAbsent(raw["permissions"]) {
            guard let arr = raw["permissions"] as? [Any], arr.count <= maxPermissions else { return nil }
            var seen: Set<String> = []
            for entry in arr {
                guard let p = entry as? [String: Any],
                    let id = p["id"] as? String, AskReducer.isValidId(id), seen.insert(id).inserted,
                    let label = sanitize(p["label"], min: 1, max: 60, multiline: false)
                else { return nil }
                let grantedAt = isAbsent(p["grantedAt"]) ? nil : sanitize(p["grantedAt"], min: 1, max: 40, multiline: false)
                permissions.append(BotConfigPermission(id: id, label: label, grantedAt: grantedAt))
            }
        }

        var settings: [BotConfigSetting] = []
        if !isAbsent(raw["settings"]) {
            guard let arr = raw["settings"] as? [Any], arr.count <= maxSettings else { return nil }
            var seen: Set<String> = []
            for entry in arr {
                guard let s = entry as? [String: Any],
                    let id = s["id"] as? String, AskReducer.isValidId(id), seen.insert(id).inserted,
                    let label = sanitize(s["label"], min: 1, max: 60, multiline: false),
                    let kind = s["kind"] as? String
                else { return nil }
                if kind == "toggle" {
                    guard let val = strictBool(s["value"]), isAbsent(s["options"]) else { return nil }
                    settings.append(BotConfigSetting(id: id, label: label, value: .toggle(val)))
                } else if kind == "select" {
                    guard let rawOpts = s["options"] as? [Any], (2...8).contains(rawOpts.count) else { return nil }
                    var opts: [String] = []
                    var optSet: Set<String> = []
                    for o in rawOpts {
                        guard let clean = sanitize(o, min: 1, max: 40, multiline: false),
                            optSet.insert(clean).inserted
                        else { return nil }
                        opts.append(clean)
                    }
                    guard let val = sanitize(s["value"], min: 1, max: 40, multiline: false), optSet.contains(val) else {
                        return nil
                    }
                    var optionLabels: [String: String] = [:]
                    if let rawLabels = s["optionLabels"] as? [String: Any] {
                        for opt in opts {
                            if let cleanLabel = sanitize(rawLabels[opt], min: 1, max: 120, multiline: false) {
                                optionLabels[opt] = cleanLabel
                            }
                        }
                    }
                    settings.append(
                        BotConfigSetting(
                            id: id, label: label,
                            value: .select(value: val, options: opts, optionLabels: optionLabels)))
                } else {
                    return nil
                }
            }
        }

        var commands: [BotConfigCommand] = []
        if !isAbsent(raw["commands"]) {
            guard let arr = raw["commands"] as? [Any], arr.count <= maxCommands else { return nil }
            var seen: Set<String> = []
            for entry in arr {
                guard let c = entry as? [String: Any],
                    let name = c["name"] as? String, AskReducer.isValidId(name),
                    seen.insert(name.lowercased()).inserted
                else { return nil }

                let description: String
                if isAbsent(c["description"]) {
                    description = ""
                } else {
                    guard let desc = sanitize(c["description"], min: 0, max: 100, multiline: false) else { return nil }
                    description = desc
                }

                let args: String?
                if isAbsent(c["args"]) {
                    args = nil
                } else {
                    guard let cleanedArgs = sanitize(c["args"], min: 1, max: 60, multiline: false) else { return nil }
                    args = cleanedArgs
                }

                var options: [String] = []
                if !isAbsent(c["options"]) {
                    guard let rawOpts = c["options"] as? [Any], rawOpts.count <= maxCommandOptions else { return nil }
                    var optSet: Set<String> = []
                    for o in rawOpts {
                        guard let clean = sanitize(o, min: 1, max: 40, multiline: false),
                            optSet.insert(clean.lowercased()).inserted
                        else { return nil }
                        options.append(clean)
                    }
                }

                commands.append(
                    BotConfigCommand(name: name, description: description, args: args, options: options))
            }
        }

        return BotConfigSnapshot(
            seq: seq,
            state: state,
            title: title,
            isSubbot: isSubbot,
            notice: notice,
            documents: documents,
            routines: routines,
            routineDetail: routineDetail,
            permissions: permissions,
            settings: settings,
            commands: commands
        )
    }

    nonisolated static func validateAction(_ raw: [String: Any], snapshot: BotConfigSnapshot) -> BotConfigPendingAction? {
        guard snapshot.state == .open,
            strictInt(raw["v"]) == version,
            strictInt(raw["seq"]) == snapshot.seq,
            let action = raw["action"] as? String
        else { return nil }

        if action == "close" {
            return .close(seq: snapshot.seq)
        }
        guard let id = raw["id"] as? String, AskReducer.isValidId(id) else { return nil }

        switch action {
        case "update_document":
            guard let doc = snapshot.documents.first(where: { $0.id == id }), doc.editable,
                let baseRev = sanitize(raw["baseRev"], min: 1, max: 32, multiline: false),
                let content = sanitize(raw["content"], min: 0, max: maxDocContentCodePoints, multiline: true)
            else { return nil }
            return .updateDocument(seq: snapshot.seq, id: id, baseRev: baseRev, content: content)
        case "toggle_routine":
            guard snapshot.routines.contains(where: { $0.id == id }),
                let enabled = strictBool(raw["enabled"])
            else { return nil }
            return .toggleRoutine(seq: snapshot.seq, id: id, enabled: enabled)
        case "run_routine":
            guard let routine = snapshot.routines.first(where: { $0.id == id }), routine.canRunNow else { return nil }
            return .runRoutine(seq: snapshot.seq, id: id)
        case "open_routine":
            guard snapshot.routines.contains(where: { $0.id == id }) else { return nil }
            return .openRoutine(seq: snapshot.seq, id: id)
        case "update_routine":
            guard let routine = snapshot.routines.first(where: { $0.id == id }), routine.canEdit,
                let baseRev = sanitize(raw["baseRev"], min: 1, max: 32, multiline: false)
            else { return nil }
            let prompt: String?
            if isAbsent(raw["prompt"]) {
                prompt = nil
            } else {
                guard let clean = sanitize(raw["prompt"], min: 1, max: maxRoutinePromptCodePoints, multiline: true)
                else { return nil }
                prompt = clean
            }
            let spec: BotConfigRoutineScheduleSpec?
            if isAbsent(raw["spec"]) {
                spec = nil
            } else {
                guard let parsed = parseScheduleSpec(raw["spec"]) else { return nil }
                spec = parsed
            }
            guard prompt != nil || spec != nil else { return nil }
            return .updateRoutine(seq: snapshot.seq, id: id, baseRev: baseRev, prompt: prompt, spec: spec)
        case "delete_routine":
            guard let routine = snapshot.routines.first(where: { $0.id == id }), routine.canDelete else { return nil }
            return .deleteRoutine(seq: snapshot.seq, id: id)
        case "revoke_permission":
            guard snapshot.permissions.contains(where: { $0.id == id }) else { return nil }
            return .revokePermission(seq: snapshot.seq, id: id)
        case "set_setting":
            guard let setting = snapshot.settings.first(where: { $0.id == id }) else { return nil }
            switch setting.value {
            case .toggle:
                guard let b = strictBool(raw["value"]) else { return nil }
                return .setSettingBool(seq: snapshot.seq, id: id, value: b)
            case .select(_, let options, _):
                guard let str = raw["value"] as? String, options.contains(str) else { return nil }
                return .setSettingString(seq: snapshot.seq, id: id, value: str)
            }
        default:
            return nil
        }
    }

    nonisolated static func encodeAction(
        _ action: BotConfigPendingAction, summary: String?, snapshot: BotConfigSnapshot
    ) -> String? {
        try? encodeActionResult(action, summary: summary, snapshot: snapshot).get()
    }

    nonisolated static func encodeActionResult(
        _ action: BotConfigPendingAction, summary: String?, snapshot: BotConfigSnapshot
    ) -> Result<String, BotConfigEncodeError> {
        guard snapshot.state == .open else { return .failure(.staleState) }
        let actionSeq: Int
        var payload: [String: Any] = ["v": version]
        switch action {
        case .updateDocument(let seq, let id, let baseRev, let content):
            actionSeq = seq
            payload["action"] = "update_document"
            payload["id"] = id
            payload["baseRev"] = baseRev
            payload["content"] = content
        case .toggleRoutine(let seq, let id, let enabled):
            actionSeq = seq
            payload["action"] = "toggle_routine"
            payload["id"] = id
            payload["enabled"] = enabled
        case .runRoutine(let seq, let id):
            actionSeq = seq
            payload["action"] = "run_routine"
            payload["id"] = id
        case .openRoutine(let seq, let id):
            actionSeq = seq
            payload["action"] = "open_routine"
            payload["id"] = id
        case .updateRoutine(let seq, let id, let baseRev, let prompt, let spec):
            actionSeq = seq
            payload["action"] = "update_routine"
            payload["id"] = id
            payload["baseRev"] = baseRev
            if let prompt { payload["prompt"] = prompt }
            if let spec { payload["spec"] = encodeScheduleSpec(spec) }
        case .deleteRoutine(let seq, let id):
            actionSeq = seq
            payload["action"] = "delete_routine"
            payload["id"] = id
        case .revokePermission(let seq, let id):
            actionSeq = seq
            payload["action"] = "revoke_permission"
            payload["id"] = id
        case .setSettingBool(let seq, let id, let value):
            actionSeq = seq
            payload["action"] = "set_setting"
            payload["id"] = id
            payload["value"] = value
        case .setSettingString(let seq, let id, let value):
            actionSeq = seq
            payload["action"] = "set_setting"
            payload["id"] = id
            payload["value"] = value
        case .close(let seq):
            actionSeq = seq
            payload["action"] = "close"
        }
        guard actionSeq == snapshot.seq else { return .failure(.staleState) }
        payload["seq"] = actionSeq

        guard validateAction(payload, snapshot: snapshot) != nil else {
            return .failure(.invalidValue)
        }
        var envelope: [String: Any] = ["payload": payload]
        if let summary, !summary.isEmpty {
            envelope["summary"] = summary
        }
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
            let json = String(data: data, encoding: .utf8)
        else { return .failure(.invalidValue) }
        guard data.count <= maxUpdateBytes else { return .failure(.payloadTooLarge) }
        return .success(json)
    }

    nonisolated static func encodedActionByteCount(
        _ action: BotConfigPendingAction, summary: String?, snapshot: BotConfigSnapshot
    ) -> Int? {
        var payload: [String: Any] = ["v": version, "seq": snapshot.seq]
        switch action {
        case .updateDocument(_, let id, let baseRev, let content):
            payload["action"] = "update_document"
            payload["id"] = id
            payload["baseRev"] = baseRev
            payload["content"] = content
        case .updateRoutine(_, let id, let baseRev, let prompt, let spec):
            payload["action"] = "update_routine"
            payload["id"] = id
            payload["baseRev"] = baseRev
            if let prompt { payload["prompt"] = prompt }
            if let spec { payload["spec"] = encodeScheduleSpec(spec) }
        default:
            return nil
        }
        var envelope: [String: Any] = ["payload": payload]
        if let summary, !summary.isEmpty {
            envelope["summary"] = summary
        }
        return (try? JSONSerialization.data(withJSONObject: envelope))?.count
    }

    private nonisolated static func parseScheduleSpec(_ value: Any?) -> BotConfigRoutineScheduleSpec? {
        guard let obj = value as? [String: Any], let kind = obj["kind"] as? String else { return nil }
        if kind == "every" {
            guard let minutes = strictInt(obj["minutes"]), (15...43_200).contains(minutes) else { return nil }
            return .every(minutes: minutes)
        }
        if kind == "daily" {
            guard let days = obj["days"] as? String, days == "all" || days == "weekdays",
                let hour = strictInt(obj["hour"]), (0...23).contains(hour),
                let minute = strictInt(obj["minute"]), (0...59).contains(minute),
                let tz = sanitize(obj["tz"], min: 1, max: 64, multiline: false),
                TimeZone(identifier: tz) != nil
            else { return nil }
            return .daily(days: days, hour: hour, minute: minute, tz: tz)
        }
        return nil
    }

    private nonisolated static func encodeScheduleSpec(_ spec: BotConfigRoutineScheduleSpec) -> [String: Any] {
        switch spec {
        case .every(let minutes):
            return ["kind": "every", "minutes": minutes]
        case .daily(let days, let hour, let minute, let tz):
            return ["kind": "daily", "days": days, "hour": hour, "minute": minute, "tz": tz]
        }
    }

    private nonisolated static func isAbsent(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    private nonisolated static func strictInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
            num.doubleValue == Double(num.intValue)
        else { return nil }
        return num.intValue
    }

    private nonisolated static func strictBool(_ value: Any?) -> Bool? {
        guard let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private nonisolated static func sanitize(_ value: Any?, min: Int, max: Int, multiline: Bool) -> String? {
        guard let str = value as? String else { return nil }
        return WebxdcTextSanitizer.sanitize(
            str,
            minCodePoints: min,
            maxCodePoints: max,
            multiline: multiline,
            allowTab: multiline,
            normalizeLineEndings: multiline,
            trim: !multiline,
            stripLineSeparators: true
        )
    }
}
