import AppKit
import Chatmail

extension ChatViewController {
    func openBotConfigSheet(messageId: Int? = nil) {
        BotConfigSheetController.present(from: self, store: store, item: item, messageId: messageId)
    }

    func updateBotConfigAndCommands() {
        let isSingle = store.chat?.chatType == "Single"
        let isGroup = store.chat?.chatType == "Group"
        let isAccepted = store.chat?.isContactRequest != true && store.chat?.canSend == true

        if isSingle, let peer = store.peer {
            botContactsTask?.cancel()
            botContactsKey = "single:\(peer.id):\(peer.isBot)"
            botContacts = peer.isBot ? [peer] : []
        } else if isGroup, let ids = store.chat?.contactIds {
            let key = "group:\(ids.map(String.init).joined(separator: ","))"
            if botContactsKey != key {
                botContactsKey = key
                botContactsTask?.cancel()
                if !store.members.isEmpty, Set(store.members.map(\.id)) == Set(ids) {
                    self.botContacts = store.members.filter(\.isBot)
                } else {
                    botContactsTask = Task { [weak self, client = session.client, store] in
                        guard let contacts = try? await client.chatMembers(accountId: store.accountId, chatId: store.chatId),
                            !Task.isCancelled, let self, self.botContactsKey == key
                        else { return }
                        self.botContacts = contacts.filter(\.isBot)
                        self.applyEffectiveBotCommands()
                    }
                }
            }
        } else {
            botContactsTask?.cancel()
            botContactsKey = nil
            botContacts = []
        }

        if store.isOneToOneBotChat, isAccepted {
            BotProfileIndex.shared.markBotChat(accountId: store.accountId, chatId: store.chatId)
            BotRuntimeRegistry.shared.ensureRuntime(accountId: store.accountId, client: session.client)
            let newestId = store.messages.last?.id ?? 0
            let discoverKey = "\(store.accountId):\(store.chatId):\(store.messages.count):\(newestId)"
            if lastBotConfigDiscoverKey != discoverKey {
                lastBotConfigDiscoverKey = discoverKey
                let messages = store.messages
                let accountId = store.accountId
                let chatId = store.chatId
                botConfigDiscoverTask?.cancel()
                botConfigDiscoverTask = Task {
                    _ = await BotConfigStore.shared.discoverLatest(
                        in: messages, accountId: accountId, chatId: chatId)
                }
            }
        }

        applyEffectiveBotCommands()
    }

    private func applyEffectiveBotCommands() {
        let isBotChat = store.isOneToOneBotChat
        let botPeer = botContacts.first ?? store.botPeer
        let snapshot: BotConfigSnapshot?
        if isBotChat,
            let msgId = BotConfigStore.shared.latestMessageId(accountId: store.accountId, chatId: store.chatId)
        {
            snapshot = BotConfigStore.shared.state(accountId: store.accountId, messageId: msgId)?.snapshot
        } else {
            snapshot = nil
        }
        let botIds = botContacts.map { "\($0.id):\($0.status)" }.joined(separator: ",")
        let key =
            "\(isBotChat)|\(botPeer?.id ?? 0)|\(botIds)|\(store.messages.count)|\(store.messages.last?.id ?? 0)|\(snapshot?.seq ?? -1)|\(snapshot?.state.rawValue ?? "")"
        guard key != lastBotCommandsKey else { return }
        lastBotCommandsKey = key
        composer.botCommands = Self.effectiveBotCommands(
            isSingleChat: isBotChat,
            peer: botPeer,
            bots: botContacts,
            messages: store.messages,
            configSnapshot: snapshot
        )
    }

    /// Prefers structured commands from an open `BotConfigSnapshot` in 1:1 / 2-member bot chats, falling back to `BotCommands.merge`.
    static func effectiveBotCommands(
        isSingleChat: Bool,
        peer: PeerContact?,
        bots: [PeerContact],
        messages: [ChatMessage],
        configSnapshot: BotConfigSnapshot?
    ) -> [BotCommand] {
        if isSingleChat, let peer, peer.isBot,
            let snapshot = configSnapshot, snapshot.state == .open, !snapshot.commands.isEmpty
        {
            let member = bots.first.map { MentionRoster.Member($0) } ?? MentionRoster.Member(peer)
            return BotCommands.fromConfig(snapshot.commands, bot: member)
        }
        guard let first = bots.first else { return [] }
        let status = bots.flatMap { BotCommands.parse(status: $0.status, bot: MentionRoster.Member($0)) }
        let seen = BotCommands.seen(in: messages, botIds: Set(bots.map(\.id)))
        return BotCommands.merge(status: status, seen: seen, bot: MentionRoster.Member(first))
    }
}
