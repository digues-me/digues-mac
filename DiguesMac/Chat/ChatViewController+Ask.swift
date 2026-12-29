import AppKit
import Chatmail

@MainActor
extension ChatViewController {
    func attachAskStore() {
        AskStore.shared.attach(client: session.client, events: session.macEvents)
    }

    var canSendAskUpdate: Bool {
        ChatChange.canSendWebxdcUpdate(in: store.chat)
    }

    /// Avoids flashing the web runner while an incoming 1:1 bot `.askV1` card is still loading its native state.
    func isPendingNativeAskCard(_ message: ChatMessage) -> Bool {
        guard !message.isOutgoing, store.isOneToOneBotChat, message.viewType == "Webxdc",
            (message.downloadState ?? "Done") == "Done", message.file != nil
        else { return false }
        let resolution = WebxdcNativeStore.shared.resolution(accountId: store.accountId, messageId: message.id)
        guard let resolution else { return true }
        if case .supported(.askV1) = resolution,
            AskStore.shared.state(accountId: store.accountId, messageId: message.id) == nil
        {
            return true
        }
        return false
    }

    func returnFocusFromAskCard() {
        if !composer.isHiddenOrHasHiddenAncestor {
            composer.focus()
        } else {
            view.window?.makeFirstResponder(view)
        }
    }
}
