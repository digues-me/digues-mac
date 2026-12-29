import Chatmail
import Foundation
import Testing

@testable import Digues

struct BotConfigReducerTests {
    @Test func openPendingToggleAndEchoedSeq2() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "documents": [
                    { "id": "soul", "name": "SOUL.md", "rev": "r1", "editable": true, "content": "Be concise." }
                  ],
                  "routines": [
                    { "id": "daily", "label": "Daily check-in", "schedule": "Every 24h", "enabled": false, "canRunNow": true }
                  ],
                  "settings": [
                    { "id": "model", "label": "Model", "kind": "select", "value": "fast", "options": ["fast", "deep"] }
                  ]
                }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "toggle_routine", "id": "daily", "enabled": true }
              },
              {
                "payload": {
                  "v": 1,
                  "seq": 2,
                  "state": "open",
                  "title": "Minai settings",
                  "notice": "Enabled Daily check-in",
                  "documents": [
                    { "id": "soul", "name": "SOUL.md", "rev": "r1", "editable": true, "content": "Be concise." }
                  ],
                  "routines": [
                    { "id": "daily", "label": "Daily check-in", "schedule": "Every 24h", "enabled": true, "canRunNow": true }
                  ],
                  "settings": [
                    { "id": "model", "label": "Model", "kind": "select", "value": "fast", "options": ["fast", "deep"] }
                  ]
                }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        #expect(reduced.snapshot?.seq == 2)
        #expect(reduced.snapshot?.notice == "Enabled Daily check-in")
        #expect(reduced.snapshot?.routines.first?.enabled == true)
        #expect(reduced.pendingAction == nil)
    }

    @Test func staleSeqIgnoredAndValidPendingDocumentKept() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "documents": [
                    { "id": "memory", "name": "MEMORY.md", "rev": "r3", "editable": true, "content": "- Old fact" }
                  ]
                }
              },
              {
                "payload": { "v": 1, "seq": 99, "action": "update_document", "id": "memory", "baseRev": "r3", "content": "- Wrong seq" }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "update_document", "id": "memory", "baseRev": "r3", "content": "- New fact" }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        #expect(reduced.snapshot?.seq == 1)
        #expect(
            reduced.pendingAction
                == .updateDocument(seq: 1, id: "memory", baseRev: "r3", content: "- New fact")
        )
    }

    @Test func invalidEditsAndClosedTerminalDropLaterUpdates() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "documents": [
                    { "id": "rules", "name": "RULES.md", "rev": "r1", "editable": false, "content": "Read only." }
                  ],
                  "routines": [
                    { "id": "nightly", "label": "Nightly", "enabled": false, "canRunNow": false }
                  ]
                }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "update_document", "id": "rules", "baseRev": "r1", "content": "Attempted write" }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "run_routine", "id": "nightly" }
              },
              {
                "payload": { "v": 1, "seq": 2, "state": "closed", "title": "Minai settings" }
              },
              {
                "payload": { "v": 1, "seq": 3, "state": "open", "title": "Reopen attempt" }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        #expect(reduced.snapshot?.seq == 2)
        #expect(reduced.snapshot?.state == .closed)
        #expect(reduced.pendingAction == nil)
    }

    @Test func commandsWithOptionsUpdateAndDropInvalidUpdates() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "commands": [
                    {
                      "name": "model",
                      "description": "Switch active AI model",
                      "args": "<alias|provider/model>",
                      "options": ["gpt", "glimmer"]
                    },
                    {
                      "name": "config",
                      "description": "Open bot settings"
                    }
                  ]
                }
              },
              {
                "payload": {
                  "v": 1,
                  "seq": 2,
                  "state": "open",
                  "title": "Minai settings",
                  "commands": [
                    { "name": "/bad", "description": "Invalid slash" }
                  ]
                }
              },
              {
                "payload": {
                  "v": 1,
                  "seq": 3,
                  "state": "open",
                  "title": "Minai settings",
                  "commands": [
                    {
                      "name": "model",
                      "description": "Switch active AI model",
                      "args": "<alias|provider/model>",
                      "options": ["gpt", "claude"]
                    }
                  ]
                }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        #expect(reduced.snapshot?.seq == 3)
        #expect(
            reduced.snapshot?.commands == [
                BotConfigCommand(
                    name: "model",
                    description: "Switch active AI model",
                    args: "<alias|provider/model>",
                    options: ["gpt", "claude"]
                )
            ])
    }

    @Test func deleteRoutineRequiresCanDeleteAndRoundTrips() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "routines": [
                    { "id": "legacy", "label": "Legacy", "enabled": true, "canRunNow": true },
                    { "id": "removable", "label": "Removable", "enabled": false, "canRunNow": true, "canDelete": true }
                  ]
                }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "delete_routine", "id": "legacy" }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "delete_routine", "id": "missing" }
              },
              {
                "payload": { "v": 1, "seq": 1, "action": "delete_routine", "id": "removable" }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        #expect(reduced.snapshot?.routines.first(where: { $0.id == "legacy" })?.canDelete == false)
        #expect(reduced.snapshot?.routines.first(where: { $0.id == "removable" })?.canDelete == true)
        #expect(reduced.pendingAction == .deleteRoutine(seq: 1, id: "removable"))

        let snapshot = reduced.snapshot!
        #expect(
            BotConfigReducer.encodeAction(.deleteRoutine(seq: 1, id: "legacy"), summary: "Deleted Legacy", snapshot: snapshot)
                == nil)
        let encoded = BotConfigReducer.encodeAction(
            .deleteRoutine(seq: 1, id: "removable"), summary: "Deleted Removable", snapshot: snapshot)
        #expect(encoded != nil)
    }

    @Test func routineDetailUpdateAndRevokePermissionRoundTrip() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "El Llop settings",
                  "routines": [
                    {
                      "id": "morning",
                      "label": "Morning",
                      "schedule": "Daily 08:00 (Europe/Madrid)",
                      "enabled": true,
                      "canRunNow": true,
                      "canEdit": true,
                      "canDelete": true,
                      "summary": "Check inbox",
                      "rev": "r-1234abcd",
                      "spec": { "kind": "daily", "days": "all", "hour": 8, "minute": 0, "tz": "Europe/Madrid" },
                      "runs": 5,
                      "lastStatus": "ok"
                    }
                  ],
                  "routineDetail": {
                    "id": "morning",
                    "rev": "r-1234abcd",
                    "prompt": "Check inbox and summarize top 3 items.",
                    "editable": true
                  },
                  "permissions": [
                    { "id": "allow_abc123", "label": "Read T3 threads", "grantedAt": "2026-12-28T10:00:00.000Z" }
                  ]
                }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        let snap = reduced.snapshot!
        #expect(snap.routines.first?.canEdit == true)
        #expect(snap.routines.first?.summary == "Check inbox")
        #expect(snap.routines.first?.runs == 5)
        #expect(snap.routineDetail?.prompt == "Check inbox and summarize top 3 items.")
        #expect(snap.permissions.count == 1)

        let openEncoded = BotConfigReducer.encodeAction(
            .openRoutine(seq: 1, id: "morning"), summary: "Opened Morning", snapshot: snap)
        #expect(openEncoded != nil)

        let invalidUpdate = BotConfigReducer.encodeAction(
            .updateRoutine(seq: 1, id: "morning", baseRev: "r-1234abcd", prompt: nil, spec: .every(minutes: 5)),
            summary: "Updated Morning", snapshot: snap)
        #expect(invalidUpdate == nil)

        let validUpdate = BotConfigReducer.encodeAction(
            .updateRoutine(
                seq: 1, id: "morning", baseRev: "r-1234abcd",
                prompt: "New prompt",
                spec: .daily(days: "weekdays", hour: 9, minute: 15, tz: "Europe/Madrid")),
            summary: "Updated Morning", snapshot: snap)
        #expect(validUpdate != nil)

        let revokeEncoded = BotConfigReducer.encodeAction(
            .revokePermission(seq: 1, id: "allow_abc123"), summary: "Revoked Read T3 threads", snapshot: snap)
        #expect(revokeEncoded != nil)
    }

    @Test func incrementalReductionTracksSerialAndState() {
        let firstBatch = """
            [
              {"serial": 4, "payload": {"v": 1, "seq": 1, "state": "open", "title": "Bot", "documents": [], "routines": [], "settings": []}}
            ]
            """
        let step1 = BotConfigReducer.decodeAndReduceIncremental(json: firstBatch, initial: .empty, lastSerial: 0)
        #expect(step1.lastSerial == 4)
        #expect(step1.state.snapshot?.seq == 1)

        let secondBatch = """
            [
              {"serial": 7, "payload": {"v": 1, "seq": 2, "state": "open", "title": "Bot v2", "documents": [], "routines": [], "settings": []}}
            ]
            """
        let step2 = BotConfigReducer.decodeAndReduceIncremental(
            json: secondBatch, initial: step1.state, lastSerial: step1.lastSerial)
        #expect(step2.lastSerial == 7)
        #expect(step2.state.snapshot?.seq == 2)
        #expect(step2.state.snapshot?.title == "Bot v2")
    }

    @MainActor @Test func forgetClearsPersistedLatestKeysForProfile() {
        let key = "digues.botConfig.latest.98765.42"
        UserDefaults.standard.set(123, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        BotConfigStore.shared.forget(accountId: 98_765)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
    }

    @Test func encodeActionResultReturnsTypedErrorsAndOmitsNilSummary() {
        let snap = BotConfigSnapshot(
            seq: 2,
            state: .open,
            title: "Minai",
            notice: nil,
            documents: [
                BotConfigDocument(id: "soul", name: "SOUL.md", rev: "r1", editable: true, content: "Hi")
            ],
            routines: [
                BotConfigRoutine(id: "daily", label: "Daily", schedule: "Every 1h", enabled: true, canRunNow: true)
            ],
            settings: []
        )

        let stale = BotConfigReducer.encodeActionResult(
            .toggleRoutine(seq: 1, id: "daily", enabled: false), summary: nil, snapshot: snap)
        #expect(stale == .failure(.staleState))

        let tooLargeText = String(repeating: "é", count: 4_000)
        let tooLarge = BotConfigReducer.encodeActionResult(
            .updateDocument(seq: 2, id: "soul", baseRev: "r1", content: tooLargeText),
            summary: String(repeating: "x", count: 500),
            snapshot: snap)
        #expect(tooLarge == .failure(.payloadTooLarge))

        let openResult = BotConfigReducer.encodeActionResult(
            .openRoutine(seq: 2, id: "daily"), summary: nil, snapshot: snap)
        guard case .success(let json) = openResult else {
            Issue.record("Expected openRoutine to encode cleanly")
            return
        }
        #expect(!json.contains("\"summary\""))
        #expect(BotConfigPendingAction.openRoutine(seq: 2, id: "daily").isReadOnly)
        #expect(BotConfigPendingAction.openRoutine(seq: 2, id: "daily").targetKey == "routine-detail:daily")
    }

    @MainActor @Test func storeTimeoutClearsPendingLockAndRecordsPerTargetError() async {
        final class SilentBotCore: CoreClient, @unchecked Sendable {
            let initialJson = """
                [
                  {
                    "serial": 1,
                    "payload": {
                      "v": 1,
                      "seq": 1,
                      "state": "open",
                      "title": "Minai",
                      "documents": [],
                      "routines": [
                        { "id": "daily", "label": "Daily", "schedule": "Every 1h", "enabled": false, "canRunNow": true }
                      ],
                      "settings": [
                        { "id": "model", "label": "Model", "kind": "select", "value": "fast", "options": ["fast", "deep"] }
                      ]
                    }
                  }
                ]
                """
            func request<R: Decodable & Sendable>(
                _ method: String, _ params: [any Encodable & Sendable], as type: R.Type
            ) async throws -> R {
                if method == "get_webxdc_status_updates", let result = initialJson as? R {
                    return result
                }
                if method == "send_webxdc_status_update" {
                    return try JSONDecoder().decode(R.self, from: Data("null".utf8))
                }
                throw CancellationError()
            }
        }

        let core = SilentBotCore()
        let store = BotConfigStore()
        let events = EventDispatcher(client: core)
        store.attach(client: core, events: events)
        defer { UserDefaults.standard.removeObject(forKey: "digues.botConfig.latest.1.10") }
        await store.load(accountId: 1, chatId: 10, messageId: 100)

        let sent = await store.sendAction(
            .toggleRoutine(seq: 1, id: "daily", enabled: true),
            summary: "Enabled Daily",
            accountId: 1,
            messageId: 100,
            timeoutSeconds: 0.05
        )
        #expect(sent)
        #expect(store.isPending(accountId: 1, messageId: 100, target: "routine:daily"))
        // Unrelated targets stay unlocked while one target is waiting.
        #expect(!store.isPending(accountId: 1, messageId: 100, target: "setting:model"))

        try? await Task.sleep(for: .milliseconds(120))
        #expect(!store.isPending(accountId: 1, messageId: 100, target: "routine:daily"))
        #expect(store.error(accountId: 1, messageId: 100, target: "routine:daily") != nil)
    }

    @Test func selectSettingParsesOptionalOptionLabels() {
        let json = """
            [
              {
                "payload": {
                  "v": 1,
                  "seq": 1,
                  "state": "open",
                  "title": "Minai settings",
                  "settings": [
                    {
                      "id": "model",
                      "label": "Model",
                      "kind": "select",
                      "value": "glimmer",
                      "options": ["glimmer", "qwen"],
                      "optionLabels": {
                        "glimmer": "glimmer · Muse-Glimmer-1.5-30B-Uncensored-MLX-oQ6e",
                        "qwen": "qwen · Qwen4-35B-A3B-Uncensored-MLX-oQ4e",
                        "ignored": "should not be kept"
                      }
                    }
                  ]
                }
              }
            ]
            """

        let reduced = BotConfigReducer.decodeAndReduce(json: json)
        guard case .select(let value, let options, let labels) = reduced.snapshot?.settings.first?.value else {
            Issue.record("Expected select setting")
            return
        }
        #expect(value == "glimmer")
        #expect(options == ["glimmer", "qwen"])
        #expect(labels["glimmer"] == "glimmer · Muse-Glimmer-1.5-30B-Uncensored-MLX-oQ6e")
        #expect(labels["qwen"] == "qwen · Qwen4-35B-A3B-Uncensored-MLX-oQ4e")
        #expect(labels["ignored"] == nil)
    }
}
