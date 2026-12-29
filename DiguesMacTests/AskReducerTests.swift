import Foundation
import Testing

@testable import Digues

struct AskReducerTests {
    // MARK: - Conformance Fixtures (webxdc-native v0.1.0, fixtures/ask/v1/*.json)

    @Test(arguments: Self.conformanceFixtures)
    func passesConformanceFixture(_ fixture: ConformanceFixture) throws {
        let data = try #require(fixture.json.data(using: .utf8))
        let root = try #require(AskJSONValue.parse(data))
        let obj = try #require(root.objectValue)
        let updates = try #require(obj["updates"]?.arrayValue)
        let expectedObj = try #require(obj["expected"]?.objectValue)

        let actual = AskReducer.reduce(updates)
        let expected = try Self.parseExpected(expectedObj)

        #expect(actual == expected, "Fixture failed: \(fixture.name)")
    }

    // MARK: - Sanitization & Edge Cases

    @Test func stripsControlAndBidiMarksWhilePreservingZWJAndEmoji() {
        let withBidi =
            "\u{202E}\u{061C}\u{2066}Hello\u{200F}\u{0007} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{FE0F}\u{2069}  "
        let single = AskTextSanitizer.sanitize(withBidi, maxCodePoints: 60, multiline: false)
        #expect(single == "Hello \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{FE0F}")

        // Newline is stripped in single-line mode and kept in multiline mode.
        #expect(AskTextSanitizer.sanitize("Line 1\nLine 2", maxCodePoints: 60, multiline: false) == "Line 1Line 2")
        #expect(AskTextSanitizer.sanitize("Line 1\nLine 2", maxCodePoints: 60, multiline: true) == "Line 1\nLine 2")

        // Blank after stripping control/bidi marks returns nil.
        #expect(AskTextSanitizer.sanitize("  \u{202E}\u{0007}\u{0000}  ", maxCodePoints: 60, multiline: false) == nil)

        // ECMAScript trim does not strip U+200B (zero-width space).
        #expect(AskTextSanitizer.sanitize("\u{200B}Hi\u{200B}", maxCodePoints: 60, multiline: false) == "\u{200B}Hi\u{200B}")
    }

    @Test func countsLengthInUnicodeCodePoints() {
        // Family emoji with ZWJ is 1 grapheme cluster but 5 Unicode scalar values.
        let zwjFamily = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(zwjFamily.unicodeScalars.count == 5)
        #expect(AskTextSanitizer.sanitize(zwjFamily, maxCodePoints: 5, multiline: false) == zwjFamily)
        #expect(AskTextSanitizer.sanitize(zwjFamily, maxCodePoints: 4, multiline: false) == nil)

        // Single astral plane emoji is 1 code point.
        let rocket = "\u{1F680}"
        #expect(AskTextSanitizer.sanitize(String(repeating: rocket, count: 60), maxCodePoints: 60) != nil)
        #expect(AskTextSanitizer.sanitize(String(repeating: rocket, count: 61), maxCodePoints: 60) == nil)
    }

    @Test func revalidatesPendingActionWhenNewerOpenSnapshotArrives() {
        let json = """
            [
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Pick one","options":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}},
              {"payload":{"v":1,"action":"answer","options":["b"]}},
              {"payload":{"v":1,"seq":2,"state":"open","prompt":"Updated choices","options":[{"id":"a","label":"A"},{"id":"c","label":"C"}]}}
            ]
            """
        let state = AskReducer.decodeAndReduce(json: json)
        #expect(state.snapshot?.seq == 2)
        // Pending action chose "b" which no longer exists in seq 2 -> must be cleared.
        #expect(state.pendingAction == nil)
    }

    @Test func keepsValidPendingActionAcrossNewerOpenSnapshot() {
        let json = """
            [
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Pick one","options":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}},
              {"payload":{"v":1,"action":"answer","options":["a"]}},
              {"payload":{"v":1,"seq":2,"state":"open","prompt":"Still picking","options":[{"id":"a","label":"Option A"},{"id":"c","label":"C"}]}}
            ]
            """
        let state = AskReducer.decodeAndReduce(json: json)
        #expect(state.snapshot?.seq == 2)
        #expect(state.pendingAction == .answer(options: ["a"], text: nil))
    }

    @Test func rejectsInvalidTypesAndMalformedSnapshots() {
        let json = """
            [
              {"payload":{"v":true,"seq":1,"state":"open","prompt":"Bool v","options":[{"id":"a","label":"A"}]}},
              {"payload":{"v":1,"seq":1.5,"state":"open","prompt":"Float seq","options":[{"id":"a","label":"A"}]}},
              {"payload":{"v":1,"seq":0,"state":"open","prompt":"Zero seq","options":[{"id":"a","label":"A"}]}},
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Empty options","options":[]}},
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Dup ids","options":[{"id":"a","label":"A"},{"id":"a","label":"B"}]}},
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Bad id","options":[{"id":"bad id!","label":"A"}]}},
              {"payload":{"v":1,"seq":1,"state":"open","prompt":"Answer on open","options":[{"id":"a","label":"A"}],"answer":{"options":["a"]}}},
              {"payload":{"v":1,"seq":1,"state":"open","title":"   ","prompt":"Blank optional title","options":[{"id":"a","label":"A"}]}}
            ]
            """
        let state = AskReducer.decodeAndReduce(json: json)
        #expect(state.snapshot == nil)
        #expect(state.pendingAction == nil)
    }

    @Test func rejectsOutOfRangeIntegersAndDeepNestingWithoutCrashing() {
        // 2^63 = 9223372036854775808 rounds to Double(Int.max) and must not trap in Int(value).
        let hugeSeq =
            #"[{"payload":{"v":1,"seq":9223372036854775808,"state":"open","prompt":"Hi","options":[{"id":"a","label":"A"}]}}]"#
        #expect(AskReducer.decodeAndReduce(json: hugeSeq).snapshot == nil)

        let hugeV =
            #"[{"payload":{"v":9223372036854775808,"seq":1,"state":"open","prompt":"Hi","options":[{"id":"a","label":"A"}]}}]"#
        #expect(AskReducer.decodeAndReduce(json: hugeV).snapshot == nil)

        // Deeply nested untrusted payload must be dropped cleanly without stack overflow.
        let deep = String(repeating: "[", count: 300) + String(repeating: "]", count: 300)
        let nested =
            #"[{"payload":{"v":1,"seq":1,"state":"open","prompt":"Hi","options":[{"id":"a","label":"A"}],"extra":\#(deep)}}]"#
        #expect(AskReducer.decodeAndReduce(json: nested).snapshot == nil)
    }

    @Test func encodesAnswerAndDismissActionsWithinUpdateByteLimit() throws {
        let snapshot = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Proceed?", details: nil,
            selection: .single,
            options: [AskOption(id: "yes", label: "Yes", description: nil, style: .primary)],
            allowFreeText: true, answer: nil)

        let encoded = try #require(AskReducer.encodeAnswer(options: ["yes"], text: "  Go ahead\u{202E} ", snapshot: snapshot))
        #expect(encoded.action == .answer(options: ["yes"], text: "Go ahead"))
        #expect(encoded.json.utf8.count <= AskReducer.maxUpdateBytes)
        #expect(encoded.json.contains("\"action\":\"answer\""))
        #expect(encoded.json.contains("\"summary\":\"Answered\""))

        // Round-trip through reducer.
        let roundTrip = AskReducer.decodeAndReduce(
            json:
                "[{\"payload\":{\"v\":1,\"seq\":1,\"state\":\"open\",\"prompt\":\"Proceed?\",\"options\":[{\"id\":\"yes\",\"label\":\"Yes\",\"style\":\"primary\"}],\"allowFreeText\":true}},\(encoded.json)]"
        )
        #expect(roundTrip.pendingAction == .answer(options: ["yes"], text: "Go ahead"))

        let dismissed = try #require(AskReducer.encodeDismiss(snapshot: snapshot))
        #expect(dismissed.action == .dismiss)
        #expect(dismissed.json.contains("\"action\":\"dismiss\""))
        #expect(dismissed.json.contains("\"summary\":\"Dismissed\""))

        // Multi-select allows combining selected options with an additional note.
        let multi = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Targets?", details: nil,
            selection: .multiple,
            options: [
                AskOption(id: "ios", label: "iOS", description: nil, style: .default),
                AskOption(id: "android", label: "Android", description: nil, style: .default),
            ],
            allowFreeText: true, answer: nil)
        let multiWithNote = try #require(
            AskReducer.encodeAnswer(options: ["ios", "android"], text: "Skip macOS for now", snapshot: multi))
        #expect(multiWithNote.action == .answer(options: ["ios", "android"], text: "Skip macOS for now"))

        // Rejects free text when allowFreeText is false.
        let noFreeText = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: nil, prompt: "Proceed?", details: nil,
            selection: .single,
            options: [AskOption(id: "yes", label: "Yes", description: nil, style: .default)],
            allowFreeText: false, answer: nil)
        #expect(AskReducer.encodeAnswer(options: [], text: "Custom", snapshot: noFreeText) == nil)
    }

    @Test func encodesBatchAnswerWithinUpdateByteLimitAndRejectsInvalidBatches() throws {
        let questions = [
            AskBatchQuestion(
                id: "db", title: nil, prompt: "Database?", details: nil, selection: .single,
                options: [
                    AskOption(id: "pg", label: "PostgreSQL", description: nil, style: .primary),
                    AskOption(id: "sqlite", label: "SQLite", description: nil, style: .default),
                ], allowFreeText: false),
            AskBatchQuestion(
                id: "env", title: nil, prompt: "Environment?", details: nil, selection: .multiple,
                options: [
                    AskOption(id: "prod", label: "Production", description: nil, style: .default)
                ], allowFreeText: true),
        ]
        let batch = AskSnapshot(
            v: 1, seq: 1, state: .open, kind: .question, title: "Setup", questions: questions, answers: nil)

        let encoded = try #require(
            AskReducer.encodeBatchAnswer(
                answers: [
                    AskBatchAnswer(id: "db", options: ["pg"], text: nil),
                    AskBatchAnswer(id: "env", options: [], text: "  Local dev  "),
                ],
                snapshot: batch))
        #expect(encoded.json.utf8.count <= AskReducer.maxUpdateBytes)
        #expect(encoded.json.contains("\"seq\":1"))
        #expect(!encoded.json.contains("\"options\":[]"))

        // Rejects incomplete batch (missing second question).
        #expect(
            AskReducer.encodeBatchAnswer(
                answers: [AskBatchAnswer(id: "db", options: ["pg"], text: nil)],
                snapshot: batch) == nil)

        // Rejects batch text > 200 code points.
        #expect(
            AskReducer.encodeBatchAnswer(
                answers: [
                    AskBatchAnswer(id: "db", options: ["pg"], text: nil),
                    AskBatchAnswer(id: "env", options: [], text: String(repeating: "a", count: 201)),
                ],
                snapshot: batch) == nil)
    }

    @Test func acceptsLongDetailsUpTo4000CodePointsAndFlagsCollapsible() throws {
        let longDetails = String(repeating: "a", count: 4_000)
        let validPayload: [String: AskJSONValue] = [
            "v": .integer(1),
            "seq": .integer(1),
            "state": .string("open"),
            "kind": .string("approval"),
            "prompt": .string("Update RULES.md?"),
            "details": .string(longDetails),
            "options": .array([
                .object(["id": .string("approve"), "label": .string("Approve"), "style": .string("primary")]),
                .object(["id": .string("deny"), "label": .string("Deny"), "style": .string("destructive")]),
            ]),
        ]
        let snap = try #require(AskReducer.validateSnapshot(validPayload))
        #expect(snap.details?.count == 4_000)
        #expect(AskReducer.isDetailsCollapsible(longDetails))
        #expect(!AskReducer.isDetailsCollapsible("Short note"))
        #expect(AskReducer.isDetailsCollapsible("L1\nL2\nL3\nL4\nL5"))

        var tooLong = validPayload
        tooLong["details"] = .string(String(repeating: "a", count: 4_001))
        #expect(AskReducer.validateSnapshot(tooLong) == nil)
    }

    // MARK: - Fixture Parsing Helpers

    struct ConformanceFixture: Sendable, CustomTestStringConvertible {
        let name: String
        let json: String
        var testDescription: String { name }
    }

    private static func parseExpected(_ expectedObj: [String: AskJSONValue]) throws -> AskReducedState {
        let snapshot: AskSnapshot?
        if let rawSnap = expectedObj["snapshot"], !rawSnap.isNull {
            let snapObj = try #require(rawSnap.objectValue)
            let validated = try #require(AskReducer.validateSnapshot(snapObj))
            snapshot = validated
        } else {
            snapshot = nil
        }

        let pendingAction: AskPendingAction?
        if let rawPending = expectedObj["pendingAction"], !rawPending.isNull {
            let pendingObj = try #require(rawPending.objectValue)
            let action = try #require(pendingObj["action"]?.stringValue)
            if action == "dismiss" {
                pendingAction = .dismiss
            } else {
                #expect(action == "answer")
                if let rawAnswers = pendingObj["answers"]?.arrayValue {
                    let seq = try #require(pendingObj["seq"]?.strictInt)
                    let parsedAnswers: [AskBatchAnswer] = try rawAnswers.map { item in
                        let obj = try #require(item.objectValue)
                        let id = try #require(obj["id"]?.stringValue)
                        let opts = obj["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
                        let text = obj["text"]?.stringValue
                        return AskBatchAnswer(id: id, options: opts, text: text)
                    }
                    pendingAction = .batchAnswer(seq: seq, answers: parsedAnswers)
                } else {
                    let opts = pendingObj["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    let text = pendingObj["text"]?.stringValue
                    pendingAction = .answer(options: opts, text: text)
                }
            }
        } else {
            pendingAction = nil
        }

        return AskReducedState(snapshot: snapshot, pendingAction: pendingAction)
    }

    static let conformanceFixtures: [ConformanceFixture] = [
        ConformanceFixture(
            name: "question-single.json",
            json: """
                {
                  "name": "single-select question answered and echoed",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "kind": "question",
                        "title": "Timezone test failure",
                        "prompt": "2 tests fail under UTC+1. How should I proceed?",
                        "selection": "single",
                        "options": [
                          { "id": "fix", "label": "Fix the tests", "style": "primary" },
                          { "id": "skip", "label": "Skip for now" }
                        ],
                        "allowFreeText": true
                      },
                      "summary": "2 tests fail under UTC+1. How should I proceed?"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["fix"]
                      },
                      "summary": "Answered"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "answered",
                        "kind": "question",
                        "title": "Timezone test failure",
                        "prompt": "2 tests fail under UTC+1. How should I proceed?",
                        "selection": "single",
                        "options": [
                          { "id": "fix", "label": "Fix the tests", "style": "primary" },
                          { "id": "skip", "label": "Skip for now" }
                        ],
                        "allowFreeText": true,
                        "answer": { "options": ["fix"] }
                      },
                      "summary": "Answered: Fix the tests"
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "answered",
                      "kind": "question",
                      "title": "Timezone test failure",
                      "prompt": "2 tests fail under UTC+1. How should I proceed?",
                      "selection": "single",
                      "options": [
                        { "id": "fix", "label": "Fix the tests", "style": "primary" },
                        { "id": "skip", "label": "Skip for now", "style": "default" }
                      ],
                      "allowFreeText": true,
                      "answer": { "options": ["fix"] }
                    },
                    "pendingAction": null
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "question-multi-pending.json",
            json: """
                {
                  "name": "multi-select question with optimistic pending answer before bot echo",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "prompt": "Which platforms should I build?",
                        "selection": "multiple",
                        "options": [
                          { "id": "ios", "label": "iOS", "description": "Simulator + TestFlight" },
                          { "id": "macos", "label": "macOS" },
                          { "id": "android", "label": "Android" }
                        ]
                      },
                      "summary": "Which platforms should I build?"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["ios", "android"]
                      },
                      "summary": "Answered"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["macos"]
                      },
                      "summary": "Duplicate ignored"
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 1,
                      "state": "open",
                      "kind": "question",
                      "prompt": "Which platforms should I build?",
                      "selection": "multiple",
                      "options": [
                        { "id": "ios", "label": "iOS", "style": "default", "description": "Simulator + TestFlight" },
                        { "id": "macos", "label": "macOS", "style": "default" },
                        { "id": "android", "label": "Android", "style": "default" }
                      ],
                      "allowFreeText": false
                    },
                    "pendingAction": {
                      "action": "answer",
                      "options": ["ios", "android"]
                    }
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "approval-confirm.json",
            json: """
                {
                  "name": "approval card with details and destructive option",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "kind": "approval",
                        "title": "Send email",
                        "prompt": "Send reply to ana@example.org?",
                        "details": "Subject: Re: Friday dinner\\nHi Ana, Friday at 7 works great.",
                        "options": [
                          { "id": "send", "label": "Send it", "style": "primary" },
                          { "id": "cancel", "label": "Don't send", "style": "destructive" }
                        ]
                      },
                      "summary": "Approval needed: Send email"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["send"]
                      },
                      "summary": "Answered"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "answered",
                        "kind": "approval",
                        "title": "Send email",
                        "prompt": "Send reply to ana@example.org?",
                        "details": "Subject: Re: Friday dinner\\nHi Ana, Friday at 7 works great.",
                        "options": [
                          { "id": "send", "label": "Send it", "style": "primary" },
                          { "id": "cancel", "label": "Don't send", "style": "destructive" }
                        ],
                        "answer": { "options": ["send"] }
                      },
                      "summary": "Approved: Send email"
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "answered",
                      "kind": "approval",
                      "title": "Send email",
                      "prompt": "Send reply to ana@example.org?",
                      "details": "Subject: Re: Friday dinner\\nHi Ana, Friday at 7 works great.",
                      "selection": "single",
                      "options": [
                        { "id": "send", "label": "Send it", "style": "primary" },
                        { "id": "cancel", "label": "Don't send", "style": "destructive" }
                      ],
                      "allowFreeText": false,
                      "answer": { "options": ["send"] }
                    },
                    "pendingAction": null
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "cancelled-terminal.json",
            json: """
                {
                  "name": "cancelled card ignores subsequent actions and snapshots",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "prompt": "Deploy to production?",
                        "options": [
                          { "id": "yes", "label": "Deploy" },
                          { "id": "no", "label": "Cancel" }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "cancelled",
                        "prompt": "Deploy to production?",
                        "options": [
                          { "id": "yes", "label": "Deploy" },
                          { "id": "no", "label": "Cancel" }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["yes"]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 3,
                        "state": "open",
                        "prompt": "Should be ignored after terminal",
                        "options": [{ "id": "yes", "label": "Deploy" }]
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "cancelled",
                      "kind": "question",
                      "prompt": "Deploy to production?",
                      "selection": "single",
                      "options": [
                        { "id": "yes", "label": "Deploy", "style": "default" },
                        { "id": "no", "label": "Cancel", "style": "default" }
                      ],
                      "allowFreeText": false
                    },
                    "pendingAction": null
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "invalid-dropped.json",
            json: """
                {
                  "name": "invalid snapshots and actions are dropped while valid state stays intact",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "open",
                        "prompt": "  \\u202EKeep this prompt\\u0007  ",
                        "options": [
                          { "id": "ok", "label": "OK" }
                        ],
                        "unknownFutureField": true
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "prompt": "Lower seq must be dropped",
                        "options": [{ "id": "ok", "label": "OK" }]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 3,
                        "state": "open",
                        "kind": "approval",
                        "selection": "multiple",
                        "prompt": "Approval cannot be multiple",
                        "options": [{ "id": "ok", "label": "OK" }]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 4,
                        "state": "answered",
                        "prompt": "Answered without answer field",
                        "options": [{ "id": "ok", "label": "OK" }]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "text": "Free text not allowed here"
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "options": ["nonexistent"]
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "open",
                      "kind": "question",
                      "prompt": "Keep this prompt",
                      "selection": "single",
                      "options": [
                        { "id": "ok", "label": "OK", "style": "default" }
                      ],
                      "allowFreeText": false
                    },
                    "pendingAction": null
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "freetext-pending-revalidated.json",
            json: """
                {
                  "name": "text-only pending answer survives a newer open snapshot that still allows free text",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "prompt": "How should I proceed?",
                        "options": [
                          { "id": "fix", "label": "Fix it" },
                          { "id": "skip", "label": "Skip" }
                        ],
                        "allowFreeText": true
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "action": "answer",
                        "text": "Fix it and add a regression test"
                      },
                      "summary": "Answered"
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "open",
                        "prompt": "How should I proceed? (updated)",
                        "options": [
                          { "id": "fix", "label": "Fix it" }
                        ],
                        "allowFreeText": true
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "open",
                      "kind": "question",
                      "prompt": "How should I proceed? (updated)",
                      "selection": "single",
                      "options": [
                        { "id": "fix", "label": "Fix it", "style": "default" }
                      ],
                      "allowFreeText": true
                    },
                    "pendingAction": {
                      "action": "answer",
                      "options": [],
                      "text": "Fix it and add a regression test"
                    }
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "question-batch-pending.json",
            json: """
                {
                  "name": "batch question with pending atomic answers",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "kind": "question",
                        "title": "Project setup",
                        "questions": [
                          {
                            "id": "db",
                            "prompt": "Which database?",
                            "options": [
                              { "id": "pg", "label": "PostgreSQL", "style": "primary" },
                              { "id": "sqlite", "label": "SQLite" }
                            ]
                          },
                          {
                            "id": "env",
                            "prompt": "Target environments?",
                            "selection": "multiple",
                            "allowFreeText": true,
                            "options": [
                              { "id": "prod", "label": "Production" },
                              { "id": "staging", "label": "Staging" }
                            ]
                          }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "action": "answer",
                        "answers": [
                          { "id": "db", "options": ["pg"] },
                          { "id": "env", "text": "Only local dev" }
                        ]
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 1,
                      "state": "open",
                      "kind": "question",
                      "title": "Project setup",
                      "questions": [
                        {
                          "id": "db",
                          "prompt": "Which database?",
                          "selection": "single",
                          "options": [
                            { "id": "pg", "label": "PostgreSQL", "style": "primary" },
                            { "id": "sqlite", "label": "SQLite", "style": "default" }
                          ],
                          "allowFreeText": false
                        },
                        {
                          "id": "env",
                          "prompt": "Target environments?",
                          "selection": "multiple",
                          "options": [
                            { "id": "prod", "label": "Production", "style": "default" },
                            { "id": "staging", "label": "Staging", "style": "default" }
                          ],
                          "allowFreeText": true
                        }
                      ]
                    },
                    "pendingAction": {
                      "action": "answer",
                      "seq": 1,
                      "answers": [
                        { "id": "db", "options": ["pg"] },
                        { "id": "env", "options": [], "text": "Only local dev" }
                      ]
                    }
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "question-batch-invalid-mixed-root.json",
            json: """
                {
                  "name": "batch snapshot mixing root prompt/options or approval kind is dropped",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "kind": "question",
                        "prompt": "Root prompt not allowed",
                        "options": [{ "id": "a", "label": "A" }],
                        "questions": [
                          { "id": "q1", "prompt": "Q1", "options": [{ "id": "a", "label": "A" }] },
                          { "id": "q2", "prompt": "Q2", "options": [{ "id": "b", "label": "B" }] }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "open",
                        "kind": "approval",
                        "questions": [
                          { "id": "q1", "prompt": "Q1", "options": [{ "id": "a", "label": "A" }] },
                          { "id": "q2", "prompt": "Q2", "options": [{ "id": "b", "label": "B" }] }
                        ]
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": null,
                    "pendingAction": null
                  }
                }
                """
        ),
        ConformanceFixture(
            name: "question-batch-stale-seq.json",
            json: """
                {
                  "name": "newer open snapshot invalidates stale batch pending action",
                  "updates": [
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "state": "open",
                        "kind": "question",
                        "questions": [
                          { "id": "q1", "prompt": "First?", "options": [{ "id": "a", "label": "A" }] },
                          { "id": "q2", "prompt": "Second?", "options": [{ "id": "b", "label": "B" }] }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 1,
                        "action": "answer",
                        "answers": [
                          { "id": "q1", "options": ["a"] },
                          { "id": "q2", "options": ["b"] }
                        ]
                      }
                    },
                    {
                      "payload": {
                        "v": 1,
                        "seq": 2,
                        "state": "open",
                        "kind": "question",
                        "questions": [
                          { "id": "q1", "prompt": "Updated first?", "options": [{ "id": "a", "label": "A" }] },
                          { "id": "q2", "prompt": "Second?", "options": [{ "id": "b", "label": "B" }] }
                        ]
                      }
                    }
                  ],
                  "expected": {
                    "snapshot": {
                      "v": 1,
                      "seq": 2,
                      "state": "open",
                      "kind": "question",
                      "questions": [
                        {
                          "id": "q1",
                          "prompt": "Updated first?",
                          "selection": "single",
                          "options": [{ "id": "a", "label": "A", "style": "default" }],
                          "allowFreeText": false
                        },
                        {
                          "id": "q2",
                          "prompt": "Second?",
                          "selection": "single",
                          "options": [{ "id": "b", "label": "B", "style": "default" }],
                          "allowFreeText": false
                        }
                      ]
                    },
                    "pendingAction": null
                  }
                }
                """
        ),
    ]
}
