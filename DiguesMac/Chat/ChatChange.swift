import Chatmail

/// A change to a whole chat, made the same way from the chat's menu and from its info page.
enum ChatChange {
    case clear, leave, delete
    /// nil mutes forever; 0 unmutes.
    case mute(Int64?)
    case block(contactId: Int, Bool)

    func perform(client: any CoreClient, accountId: Int, chatId: Int) async throws {
        switch self {
        case .clear:
            let plan = try await WebxdcNativeStore.clearHistoryPlan(client: client, accountId: accountId, chatId: chatId)
            if !plan.deleteIds.isEmpty {
                try await client.deleteMessages(accountId: accountId, messageIds: plan.deleteIds)
            }
            if plan.retainedSilentAnchors {
                _ = try? await client.request("marknoticed_chat", [accountId, chatId], as: CoreNull.self)
            }
        case .mute(let seconds):
            _ = try await client.request(
                "set_chat_mute_duration", [accountId, chatId, ChatListStore.MuteDuration(seconds: seconds)],
                as: CoreNull.self)
        case .block(let contact, let blocked):
            _ = try await client.request(blocked ? "block_contact" : "unblock_contact", [accountId, contact], as: CoreNull.self)
            if blocked {
                await PresenceStore.shared.leave(accountId: accountId, chatId: chatId)
            }
        case .leave:
            _ = try await client.request("leave_group", [accountId, chatId], as: CoreNull.self)
        case .delete:
            _ = try await client.request("delete_chat", [accountId, chatId], as: CoreNull.self)
        }
    }

    /// Accepted broadcast subscribers can still send WebXDC status updates even though `chat.canSend` is false.
    nonisolated static func canSendWebxdcUpdate(in chat: ChatInfo?) -> Bool {
        guard let chat else { return true }
        if chat.canSend != false { return true }
        return chat.chatType == "InBroadcast" && !chat.isContactRequest
    }
}
