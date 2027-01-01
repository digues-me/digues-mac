import AppKit
import Chatmail

extension ChatViewController {
    struct PresenceSyncKey: Equatable {
        let lastMessageId: Int?
        let pendingWebxdcIds: Set<Int>
        let isOneToOneBotChat: Bool
        let isPeerBlocked: Bool?
        let canSend: Bool?
        let liveStatusEnabled: Bool
    }

    func attachPresence() {
        PresenceStore.shared.attach(client: session.client, events: session.macEvents)
    }

    func startPresenceObservation() {
        if presenceLoop == nil {
            presenceLoop = ObservationLoop { [weak self] in
                self?.applyPresenceHeader()
            }
        }
        guard presenceObservers.isEmpty else { return }
        let appCenter = NotificationCenter.default
        presenceObservers.append(
            appCenter.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Switching apps stops typing/recording activity but keeps the chat online while the window stays visible.
                    PresenceStore.shared.publish(kind: .idle, accountId: self.store.accountId, chatId: self.store.chatId)
                }
            })
        presenceObservers.append(
            appCenter.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.leavePresence() }
            })
        presenceObservers.append(
            appCenter.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isChatActiveForPresence else { return }
                    self.syncPresenceChannels(force: true)
                }
            })
        presenceObservers.append(
            appCenter.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isChatActiveForPresence else { return }
                    self.syncPresenceChannels()
                }
            })
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isDisplayAsleep = true
                    self?.leavePresence()
                }
            })
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDisplayAsleep = false
                    guard self.isChatActiveForPresence else { return }
                    self.syncPresenceChannels(force: true)
                }
            })
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isDisplayAsleep = true
                    self?.leavePresence()
                }
            })
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDisplayAsleep = false
                    guard self.isChatActiveForPresence else { return }
                    self.syncPresenceChannels(force: true)
                }
            })
        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(
            distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isScreenLocked = true
                    self?.leavePresence()
                }
            })
        distributedObservers.append(
            distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isScreenLocked = false
                    guard self.isChatActiveForPresence else { return }
                    self.syncPresenceChannels(force: true)
                }
            })
    }

    func stopPresenceObservation(leaveChannel: Bool = true) {
        presenceLoop?.cancel()
        presenceLoop = nil
        for task in incomingChecks.values { task.cancel() }
        incomingChecks.removeAll()
        for observer in presenceObservers { NotificationCenter.default.removeObserver(observer) }
        presenceObservers.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        distributedObservers.removeAll()
        if leaveChannel {
            leavePresence()
        }
    }

    func syncPresenceChannels(force: Bool = false) {
        guard isChatActiveForPresence else { return }
        let isSingle = store.chat?.chatType == "Single"
        let isBotChat = store.isOneToOneBotChat
        let isAccepted = store.chat?.isContactRequest != true && store.chat?.canSend == true
        let isBlocked = store.peer?.isBlocked == true || store.botPeer?.isBlocked == true
        guard isSingle || isBotChat, isAccepted, !isBlocked else {
            if store.chat != nil {
                leavePresence()
            }
            return
        }
        let key = PresenceSyncKey(
            lastMessageId: store.messages.last?.id,
            pendingWebxdcIds: store.pendingWebxdcIds,
            isOneToOneBotChat: isBotChat,
            isPeerBlocked: isBlocked,
            canSend: store.chat?.canSend,
            liveStatusEnabled: LivePresence.shared.isEnabled(accountId: store.accountId, chatId: store.chatId))
        guard force || key != lastPresenceSyncKey else { return }
        lastPresenceSyncKey = key
        if isBotChat {
            BotProfileIndex.shared.markBotChat(accountId: store.accountId, chatId: store.chatId)
            BotRuntimeRegistry.shared.ensureRuntime(accountId: store.accountId, client: session.client)
            PresenceStore.shared.syncBotChat(
                accountId: store.accountId, chatId: store.chatId, isBot: true, isGroup: false)
            PresenceStore.shared.downloadPendingNativeApps(
                accountId: store.accountId, chatId: store.chatId, messageIds: store.pendingWebxdcIds)
        } else if isSingle, store.peer != nil {
            PresenceStore.shared.syncHumanChat(
                accountId: store.accountId, chatId: store.chatId, isBot: false, isGroup: false, isAccepted: true)
        }
    }

    func leavePresence() {
        lastPresenceSyncKey = nil
        PresenceStore.shared.publish(kind: .idle, accountId: store.accountId, chatId: store.chatId)
        PresenceStore.shared.leave(accountId: store.accountId, chatId: store.chatId)
    }

    func applyPresenceHeader() {
        let accountId = store.accountId
        let chatId = store.chatId
        let activePresence = PresenceStore.shared.active(accountId: accountId, chatId: chatId)
        let isOnline = PresenceStore.shared.isOnline(accountId: accountId, chatId: chatId)
        let botAvatar = BotAvatarStore.shared.avatar(accountId: accountId, chatId: chatId)
        let hasNative =
            PresenceStore.shared.hasNativeSupport(accountId: accountId, chatId: chatId)
            || BotConfigStore.shared.latestMessageId(accountId: accountId, chatId: chatId) != nil
        let isBot = store.isOneToOneBotChat
        let reserveLiveStatus =
            store.chat?.chatType == "Single" && store.peer?.isBot != true
            && LivePresence.shared.isEnabled(accountId: accountId, chatId: chatId)
        let previousHeight = header.preferredHeight
        header.show(
            chat: store.chat, peer: store.peer ?? store.botPeer, item: item,
            botAvatar: botAvatar, presence: activePresence, isOnline: isOnline,
            isOneToOneBotChat: isBot, hasNativeSupport: hasNative,
            reserveLiveStatusWidth: reserveLiveStatus)
        if header.preferredHeight != previousHeight {
            view.needsLayout = true
        }
    }

    /// Suppresses unread separator and jump-button bumps for silent bot packs and pending ones under 1 MiB.
    func handleIncomingMessage(_ msgId: Int) {
        guard let chat = store.chat, chat.chatType == "Single" || store.isOneToOneBotChat else {
            history.incoming(msgId)
            return
        }
        let accountId = store.accountId
        let client = session.client
        let checkId = UUID()
        incomingChecks[checkId] = Task { [weak self] in
            let silent = await MessageNotification.isSilentNativeBotApp(
                chat, accountId: accountId, msgId: msgId, client: client)
            guard let self else { return }
            self.incomingChecks.removeValue(forKey: checkId)
            guard !Task.isCancelled, !silent else { return }
            self.history.incoming(msgId)
        }
    }
}
