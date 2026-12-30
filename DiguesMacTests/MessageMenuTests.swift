import AppKit
import Chatmail
import Testing

@testable import Digues

@MainActor @Suite
struct MessageMenuTests {
    @Test(arguments: [
        ("Text", "Hello", 1, false, true),
        ("Image", "Caption", 1, false, true),
        ("File", "Notes", 1, false, true),
        ("Video", "Clip", 1, false, true),
        ("Image", "", 1, false, false),
        ("Text", "Incoming", 2, false, false),
        ("Call", "Missed call", 1, false, false),
        ("Sticker", "hi", 1, false, false),
        ("Text", "System", 1, true, false),
    ])
    func canEditTextAllowsOwnTextAndMediaCaptionsOnly(
        viewType: String, text: String, fromId: Int, isInfo: Bool, expected: Bool
    ) throws {
        let json = """
            {"id":42,"chatId":10,"fromId":\(fromId),"text":"\(text)","state":26,
             "timestamp":100,"sortTimestamp":100,"receivedTimestamp":100,
             "sender":{"id":\(fromId),"displayName":"Me","address":"me@example.org","color":"#5A8DEE"},
             "viewType":"\(viewType)","dimensionsWidth":0,"dimensionsHeight":0,
             "isInfo":\(isInfo),"systemMessageType":"Unknown"}
            """
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(message.canEditText == expected)
    }

    @Test func quickReactionsKeepAnOwnedEmojiWithinReachAndRecognizeTextPresentation() {
        let ranked = ReactionUsage.defaults
        let heart = MessageMenuReactions(owned: ["❤"], ranked: ranked)
        #expect(heart.quick == ranked)
        #expect(heart.isOwn("❤️"))
        let other = MessageMenuReactions(owned: ["🐙"], ranked: ranked)
        #expect(other.quick == Array(ranked.prefix(6)) + ["🐙"])
    }

    @Test func arrowKeysOpenThePickerAndReturnTogglesTheMatchingSearchResult() throws {
        let rect = CGRect(x: 0, y: 0, width: 560, height: 500)
        let window = NSWindow(contentRect: rect, styleMask: [], backing: .buffered, defer: true)
        let host = try #require(window.contentView)
        var sent: [String?] = []
        let menu = ChatMessageMenuView(stamp: "", groups: [], reactions: MessageMenuReactions(owned: ["🐙"])) {
            sent.append($0)
        }
        menu.present(in: host, at: .zero)
        defer { menu.dismiss(animated: false) }
        func press(_ code: UInt16) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            #expect(menu.handleKey(event))
        }
        try press(123)
        try press(36)
        let picker = try #require(menu.subviews.flatMap(\.subviews).compactMap { $0 as? MacReactionPicker }.first)
        let search = try #require(picker.subviews.compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "octopus"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try press(125)
        try press(36)
        #expect(sent == [nil])
    }
}
