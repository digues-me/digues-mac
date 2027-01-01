import Foundation
import Testing

@testable import Digues

struct FormModelTests {
    @Test func reduceFormSubmitAndRejectStaleBaseSeq() {
        let updates: [[String: Any]] = [
            [
                "payload": [
                    "v": 1,
                    "seq": 1,
                    "state": "open",
                    "title": "Book a table",
                    "fields": [
                        ["id": "date", "kind": "date", "label": "Day", "required": true],
                        ["id": "people", "kind": "number", "label": "People", "min": 1, "max": 20, "step": 1, "required": true],
                        ["id": "kids", "kind": "toggle", "label": "High chair"],
                    ],
                ]
            ],
            [
                "payload": [
                    "v": 1,
                    "action": "submit",
                    "baseSeq": 99,
                    "values": ["date": "2028-02-29", "people": 4, "kids": true],
                ]
            ],
            [
                "payload": [
                    "v": 1,
                    "action": "submit",
                    "baseSeq": 1,
                    "values": ["date": "2028-02-29", "people": 4, "kids": true],
                ]
            ],
        ]

        let reduced = FormModel.reduce(updates)
        #expect(reduced.snapshot?.seq == 1)
        #expect(reduced.snapshot?.state == .open)
        if case .submit(let baseSeq, let values) = reduced.pendingAction {
            #expect(baseSeq == 1)
            #expect(values["date"] == .date("2028-02-29"))
            #expect(values["people"] == .number(4))
            #expect(values["kids"] == .toggle(true))
        } else {
            Issue.record("Expected pending submit action")
        }
    }

    @Test func rejectsImpossibleDatesAndInvalidSteps() {
        #expect(FormModel.isValidDate("2028-02-29", withTime: false) == true)
        #expect(FormModel.isValidDate("2027-02-30", withTime: false) == false)
        #expect(FormModel.isValidDate("2028-02-29T23:59", withTime: true) == true)
        #expect(FormModel.isValidDate("2028-02-29T24:00", withTime: true) == false)
        #expect(FormModel.isValidDate("🎉🎉12", withTime: false) == false)
        #expect(FormModel.isValidDate("🎉🎉🎉🎉", withTime: true) == false)
    }
}
