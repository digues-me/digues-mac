import AppKit
import Chatmail

@MainActor
extension ChatViewController {
    func attachAskStore() {
        BotRuntimeRegistry.shared.attach(client: session.client, events: session.macEvents)
    }

    var canSendAskUpdate: Bool {
        ChatChange.canSendWebxdcUpdate(in: store.chat)
    }

    /// Avoids flashing the web runner while an incoming bot interactive card is still within its pending grace window.
    func isPendingNativeAskCard(_ message: ChatMessage) -> Bool {
        store.isPendingNativeCard(message)
    }

    func returnFocusFromAskCard() {
        if !composer.isHiddenOrHasHiddenAncestor {
            composer.focus()
        } else {
            view.window?.makeFirstResponder(view)
        }
    }
}
