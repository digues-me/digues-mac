import Chatmail
import Foundation
import Observation

/// Loads, caches, and updates `webxdc-native` `bot-config` v1 cards over core RPC without launching a WebView.
@MainActor @Observable final class BotConfigStore {
    static let shared = BotConfigStore()

    struct ChatKey: Hashable, Sendable {
        let accountId: Int
        let chatId: Int
    }

    enum OperationStatus: Equatable, Sendable {
        case pending(attemptId: UUID, sentSeq: Int, action: BotConfigPendingAction)
        case failed(String)
    }

    private static let maxTrackedCards = 64
    static let defaultTimeoutSeconds: Double = 15

    private var states: [WebxdcStore.Key: BotConfigReducedState] = [:]
    private var latestByChat: [ChatKey: Int] = [:]
    private var chatByKey: [WebxdcStore.Key: Int] = [:]
    private var errors: [WebxdcStore.Key: String] = [:]
    private var operations: [WebxdcStore.Key: [String: OperationStatus]] = [:]
    private var ignoredPendingSeq: [WebxdcStore.Key: Int] = [:]
    @ObservationIgnored private var timeouts: [WebxdcStore.Key: [String: Task<Void, Never>]] = [:]
    @ObservationIgnored private var lastSerials: [WebxdcStore.Key: Int] = [:]
    @ObservationIgnored private var accessOrder: [WebxdcStore.Key] = []
    @ObservationIgnored private var loads: [WebxdcStore.Key: Coalescer] = [:]
    @ObservationIgnored private var accountRefreshes: [Int: Coalescer] = [:]
    @ObservationIgnored private var generations: [WebxdcStore.Key: Int] = [:]
    @ObservationIgnored private var accountGenerations: [Int: Int] = [:]
    @ObservationIgnored private var client: (any CoreClient)?
    @ObservationIgnored private var events: EventDispatcher?
    @ObservationIgnored private var token: UUID?

    init() {}

    func bind(client: any CoreClient) {
        self.client = client
    }

    func attach(client: any CoreClient, events: EventDispatcher) {
        guard self.events !== events else { return }
        if let token { self.events?.unregister(token) }
        cancelAllTimeouts()
        states.removeAll()
        latestByChat.removeAll()
        chatByKey.removeAll()
        errors.removeAll()
        operations.removeAll()
        ignoredPendingSeq.removeAll()
        lastSerials.removeAll()
        accessOrder.removeAll()
        loads.removeAll()
        accountRefreshes.removeAll()
        generations.removeAll()
        self.client = client
        self.events = events
        token = events.register { [weak self] in self?.handle($0) }
    }

    func forget(accountId: Int) {
        accountGenerations[accountId, default: 0] += 1
        for (key, map) in timeouts where key.accountId == accountId {
            for task in map.values { task.cancel() }
        }
        timeouts = timeouts.filter { $0.key.accountId != accountId }
        operations = operations.filter { $0.key.accountId != accountId }
        ignoredPendingSeq = ignoredPendingSeq.filter { $0.key.accountId != accountId }
        states = states.filter { $0.key.accountId != accountId }
        latestByChat = latestByChat.filter { $0.key.accountId != accountId }
        chatByKey = chatByKey.filter { $0.key.accountId != accountId }
        errors = errors.filter { $0.key.accountId != accountId }
        lastSerials = lastSerials.filter { $0.key.accountId != accountId }
        accessOrder.removeAll { $0.accountId == accountId }
        loads = loads.filter { $0.key.accountId != accountId }
        generations = generations.filter { $0.key.accountId != accountId }
        accountRefreshes[accountId] = nil
        let prefix = "digues.botConfig.latest.\(accountId)."
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func cancelAllTimeouts() {
        for map in timeouts.values {
            for task in map.values { task.cancel() }
        }
        timeouts.removeAll()
    }

    private func touch(_ key: WebxdcStore.Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
        while accessOrder.count > Self.maxTrackedCards {
            let evicted = accessOrder.removeFirst()
            if let map = timeouts.removeValue(forKey: evicted) {
                for task in map.values { task.cancel() }
            }
            operations.removeValue(forKey: evicted)
            ignoredPendingSeq.removeValue(forKey: evicted)
            states.removeValue(forKey: evicted)
            chatByKey.removeValue(forKey: evicted)
            errors.removeValue(forKey: evicted)
            lastSerials.removeValue(forKey: evicted)
            loads.removeValue(forKey: evicted)
            generations.removeValue(forKey: evicted)
        }
    }

    func state(accountId: Int, messageId: Int) -> BotConfigReducedState? {
        states[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func operationStatus(accountId: Int, messageId: Int, target: String) -> OperationStatus? {
        operations[WebxdcStore.Key(accountId: accountId, messageId: messageId)]?[target]
    }

    func isPending(accountId: Int, messageId: Int, target: String) -> Bool {
        if case .pending = operationStatus(accountId: accountId, messageId: messageId, target: target) {
            return true
        }
        return false
    }

    func pendingAction(accountId: Int, messageId: Int, target: String) -> BotConfigPendingAction? {
        if case .pending(_, _, let action) = operationStatus(accountId: accountId, messageId: messageId, target: target) {
            return action
        }
        return nil
    }

    func error(accountId: Int, messageId: Int, target: String) -> String? {
        if case .failed(let message) = operationStatus(accountId: accountId, messageId: messageId, target: target) {
            return message
        }
        return nil
    }

    func clearError(accountId: Int, messageId: Int, target: String) {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if case .failed = operations[key]?[target] {
            operations[key]?.removeValue(forKey: target)
        }
    }

    func hasActivePending(accountId: Int, messageId: Int) -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let map = operations[key] else { return false }
        return map.values.contains {
            if case .pending = $0 { return true }
            return false
        }
    }

    private nonisolated static func persistedKey(accountId: Int, chatId: Int) -> String {
        "digues.botConfig.latest.\(accountId).\(chatId)"
    }

    func latestMessageId(accountId: Int, chatId: Int) -> Int? {
        if let cached = latestByChat[ChatKey(accountId: accountId, chatId: chatId)] {
            return cached
        }
        let stored = UserDefaults.standard.integer(forKey: Self.persistedKey(accountId: accountId, chatId: chatId))
        return stored > 0 ? stored : nil
    }

    func errorMessage(accountId: Int, messageId: Int) -> String? {
        errors[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func forceReload(
        accountId: Int, chatId: Int? = nil, messageId: Int, client overrideClient: (any CoreClient)? = nil
    ) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        lastSerials[key] = 0
        await load(accountId: accountId, chatId: chatId, messageId: messageId, client: overrideClient)
    }

    func load(
        accountId: Int, chatId: Int? = nil, messageId: Int, client overrideClient: (any CoreClient)? = nil
    ) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if let chatId { chatByKey[key] = chatId }
        guard let activeClient = overrideClient ?? client else { return }
        touch(key)
        let reload = loads[key] ?? Coalescer()
        loads[key] = reload
        await reload.run { [self] in
            let startedGen = generations[key] ?? 0
            let sinceSerial = lastSerials[key] ?? 0
            let baseState = sinceSerial > 0 ? (states[key] ?? .empty) : .empty
            guard loads[key] === reload,
                let json = try? await activeClient.request(
                    "get_webxdc_status_updates", [accountId, messageId, sinceSerial], as: String.self),
                loads[key] === reload,
                (generations[key] ?? 0) == startedGen
            else { return }
            let result = await Self.decodeAndReduceOffMain(json, initial: baseState, lastSerial: sinceSerial)
            guard loads[key] === reload, (generations[key] ?? 0) == startedGen else { return }
            lastSerials[key] = result.lastSerial
            if states[key] != result.state {
                states[key] = result.state
            }
            if let snap = result.state.snapshot {
                reconcileOperations(for: key, snapshotSeq: snap.seq)
                if let ignored = ignoredPendingSeq[key], snap.seq > ignored {
                    ignoredPendingSeq.removeValue(forKey: key)
                }
            }
            if let resolvedChatId = chatId ?? chatByKey[key] {
                if let snap = result.state.snapshot {
                    PresenceStore.shared.markNativeSupported(accountId: accountId, chatId: resolvedChatId)
                    if snap.isSubbot,
                        !BotProfileIndex.shared.isKnownSubbotChat(accountId: accountId, chatId: resolvedChatId),
                        !BotProfileIndex.shared.isRevokedSubbotChat(accountId: accountId, chatId: resolvedChatId),
                        let client,
                        let info = try? await client.getBasicChatInfo(accountId: accountId, chatId: resolvedChatId),
                        info.chatType == "Group", !info.isContactRequest,
                        let contactIds = try? await client.request(
                            "get_chat_contacts", [accountId, resolvedChatId], as: [Int].self)
                    {
                        let distinct = Set(contactIds)
                        if distinct.count == 2, distinct.contains(1),
                            let peerId = distinct.first(where: { $0 != 1 }),
                            let peer = try? await client.peerContact(accountId: accountId, contactId: peerId),
                            peer.isBot
                        {
                            guard loads[key] === reload, (generations[key] ?? 0) == startedGen else { return }
                            BotProfileIndex.shared.markSubbotChat(accountId: accountId, chatId: resolvedChatId)
                        }
                    }
                    guard loads[key] === reload, (generations[key] ?? 0) == startedGen else { return }
                }
                let chatKey = ChatKey(accountId: accountId, chatId: resolvedChatId)
                let udKey = Self.persistedKey(accountId: accountId, chatId: resolvedChatId)
                if let snap = result.state.snapshot, snap.state == .open {
                    if (latestByChat[chatKey] ?? 0) <= messageId {
                        latestByChat[chatKey] = messageId
                        UserDefaults.standard.set(messageId, forKey: udKey)
                    }
                } else {
                    if latestByChat[chatKey] == messageId {
                        latestByChat[chatKey] = nil
                    }
                    if UserDefaults.standard.integer(forKey: udKey) == messageId {
                        UserDefaults.standard.removeObject(forKey: udKey)
                    }
                }
            }
        }.value
    }

    private func reconcileOperations(for key: WebxdcStore.Key, snapshotSeq: Int) {
        guard var map = operations[key], !map.isEmpty else { return }
        var changed = false
        for (target, status) in map {
            if case .pending(_, let sentSeq, _) = status, snapshotSeq > sentSeq {
                timeouts[key]?[target]?.cancel()
                timeouts[key]?.removeValue(forKey: target)
                map.removeValue(forKey: target)
                changed = true
            }
        }
        if changed {
            if map.isEmpty {
                operations.removeValue(forKey: key)
            } else {
                operations[key] = map
            }
        }
    }

    /// Scans recent incoming WebXDC messages in a 1:1 bot chat to discover and load the newest open `bot-config` card
    /// even when its bubble has not been scrolled onto screen yet.
    func discoverLatest(in messages: [ChatMessage], accountId: Int, chatId: Int) async -> Int? {
        let chatKey = ChatKey(accountId: accountId, chatId: chatId)
        let currentKnown =
            latestByChat[chatKey]
            ?? {
                let stored = UserDefaults.standard.integer(forKey: Self.persistedKey(accountId: accountId, chatId: chatId))
                return stored > 0 ? stored : nil
            }()

        // Always inspect incoming WebXDC candidates newer than the cached card so a fresh `/config` card replaces stale ones.
        let candidates = messages.reversed().filter { msg in
            !msg.isOutgoing && msg.viewType == "Webxdc" && msg.file != nil
                && (msg.downloadState ?? "Done") == "Done"
        }
        for msg in candidates.prefix(20) {
            if let currentKnown, msg.id <= currentKnown { break }
            let native = await WebxdcNativeStore.shared.load(
                accountId: accountId, messageId: msg.id, file: msg.file)
            if native == .botConfigV1 {
                await load(accountId: accountId, chatId: chatId, messageId: msg.id)
                if let found = latestByChat[chatKey],
                    states[WebxdcStore.Key(accountId: accountId, messageId: found)]?.snapshot?.state == .open
                {
                    return found
                }
            }
        }

        if let existing = latestByChat[chatKey],
            states[WebxdcStore.Key(accountId: accountId, messageId: existing)]?.snapshot?.state == .open
        {
            return existing
        }
        let udKey = Self.persistedKey(accountId: accountId, chatId: chatId)
        let persisted = UserDefaults.standard.integer(forKey: udKey)
        if persisted > 0, let client {
            if let msg = try? await client.getMessage(accountId: accountId, messageId: persisted) {
                if msg.chatId == chatId && !msg.isOutgoing && msg.viewType == "Webxdc" {
                    await load(accountId: accountId, chatId: chatId, messageId: persisted)
                    if let loaded = latestByChat[chatKey],
                        states[WebxdcStore.Key(accountId: accountId, messageId: loaded)]?.snapshot?.state == .open
                    {
                        return loaded
                    }
                } else {
                    UserDefaults.standard.removeObject(forKey: udKey)
                }
            }
            // Keep persisted key on transient RPC read failure instead of discarding it.
        }
        for msg in candidates.prefix(20) {
            let native = await WebxdcNativeStore.shared.load(
                accountId: accountId, messageId: msg.id, file: msg.file)
            if native == .botConfigV1 {
                await load(accountId: accountId, chatId: chatId, messageId: msg.id)
                if let found = latestByChat[chatKey] {
                    return found
                }
            }
        }
        return latestByChat[chatKey]
    }

    @discardableResult
    func sendAction(
        _ action: BotConfigPendingAction,
        summary: String?,
        accountId: Int,
        messageId: Int,
        timeoutSeconds: Double = BotConfigStore.defaultTimeoutSeconds
    ) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        let target = action.targetKey
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            snapshot.state == .open
        else {
            setOperationError(String(localized: "These settings are out of date."), for: key, target: target)
            return false
        }

        // Prevent duplicate concurrent submission for the same target, or a second mutation racing the same card seq.
        if case .pending = operations[key]?[target] {
            return false
        }
        if !action.isReadOnly, let map = operations[key] {
            let hasOtherMutationOnSeq = map.values.contains {
                if case .pending(_, let sentSeq, let activeAction) = $0 {
                    return sentSeq == snapshot.seq && !activeAction.isReadOnly
                }
                return false
            }
            if hasOtherMutationOnSeq {
                setOperationError(
                    String(localized: "Wait for the previous change to finish, then try again."),
                    for: key,
                    target: target
                )
                return false
            }
        }

        let encoded: String
        switch BotConfigReducer.encodeActionResult(action, summary: summary, snapshot: snapshot) {
        case .success(let json):
            encoded = json
        case .failure(let encodeError):
            let message = Self.localizedEncodeError(encodeError)
            setOperationError(message, for: key, target: target)
            return false
        }

        errors[key] = nil
        let attemptId = UUID()
        let submitGen = (generations[key] ?? 0) + 1
        let startedAccountGen = accountGenerations[accountId] ?? 0
        generations[key] = submitGen

        timeouts[key]?[target]?.cancel()
        var opMap = operations[key] ?? [:]
        opMap[target] = .pending(attemptId: attemptId, sentSeq: snapshot.seq, action: action)
        operations[key] = opMap

        // Only reflect protocol pendingAction for mutations; read-only `open_routine` must never block the card.
        if !action.isReadOnly {
            states[key] = BotConfigReducedState(snapshot: snapshot, pendingAction: action)
        }

        scheduleTimeout(
            key: key,
            target: target,
            attemptId: attemptId,
            sentSeq: snapshot.seq,
            accountGen: startedAccountGen,
            seconds: timeoutSeconds
        )

        do {
            _ = try await client.request(
                "send_webxdc_status_update", [accountId, messageId, encoded, nil as String?],
                as: CoreNull.self)
            guard (accountGenerations[accountId] ?? 0) == startedAccountGen else { return true }
            Task { await load(accountId: accountId, messageId: messageId) }
            return true
        } catch {
            guard (accountGenerations[accountId] ?? 0) == startedAccountGen else { return false }
            // Ignore late failures from an older attempt that already timed out and was replaced.
            guard case .pending(let activeAttemptId, _, _) = operations[key]?[target], activeAttemptId == attemptId
            else { return false }
            timeouts[key]?[target]?.cancel()
            timeouts[key]?.removeValue(forKey: target)
            lastSerials[key] = 0
            if generations[key] == submitGen, states[key]?.pendingAction == action,
                states[key]?.snapshot == snapshot
            {
                states[key] = current
            } else {
                Task { await load(accountId: accountId, messageId: messageId) }
            }
            setOperationError(error.localizedDescription, for: key, target: target)
            return false
        }
    }

    private func setOperationError(_ message: String, for key: WebxdcStore.Key, target: String) {
        var opMap = operations[key] ?? [:]
        opMap[target] = .failed(message)
        operations[key] = opMap
        errors[key] = message
    }

    private func scheduleTimeout(
        key: WebxdcStore.Key,
        target: String,
        attemptId: UUID,
        sentSeq: Int,
        accountGen: Int,
        seconds: Double
    ) {
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, (self.accountGenerations[key.accountId] ?? 0) == accountGen else { return }
            guard case .pending(let activeAttemptId, let activeSeq, _) = self.operations[key]?[target],
                activeAttemptId == attemptId, activeSeq == sentSeq
            else {
                return
            }
            self.timeouts[key]?.removeValue(forKey: target)
            self.ignoredPendingSeq[key] = sentSeq
            self.setOperationError(
                String(localized: "The bot didn't respond. Try again."),
                for: key,
                target: target
            )
            // Clear optimistic pendingAction so controls unlock immediately.
            if let current = self.states[key], current.snapshot?.seq == sentSeq {
                self.states[key] = BotConfigReducedState(snapshot: current.snapshot, pendingAction: nil)
            }
            await self.load(accountId: key.accountId, messageId: key.messageId)
        }
        var timeoutMap = timeouts[key] ?? [:]
        timeoutMap[target] = task
        timeouts[key] = timeoutMap
    }

    private static func localizedEncodeError(_ error: BotConfigEncodeError) -> String {
        switch error {
        case .payloadTooLarge:
            String(localized: "The change is too large to send.")
        case .staleState:
            String(localized: "Settings changed while you were editing. Refresh and try again.")
        case .invalidValue, .unsupported:
            String(localized: "This change couldn't be sent.")
        }
    }

    func handle(_ event: CoreEvent) {
        if event.kind == .overflow {
            let accounts = Set(loads.keys.map(\.accountId))
            for accountId in accounts {
                refreshAccount(accountId)
            }
            return
        }
        guard event.kind == .unknown("WebxdcStatusUpdate") || event.kind == .msgsChanged else { return }
        if let messageId = event.msgId, messageId > 0 {
            let key = WebxdcStore.Key(accountId: event.contextId, messageId: messageId)
            guard loads[key] != nil else { return }
            Task { await load(accountId: key.accountId, messageId: key.messageId) }
        } else {
            refreshAccount(event.contextId)
        }
    }

    private func refreshAccount(_ accountId: Int) {
        let keys = Array(loads.keys.filter { $0.accountId == accountId })
        guard !keys.isEmpty else { return }
        let coalescer = accountRefreshes[accountId] ?? Coalescer()
        accountRefreshes[accountId] = coalescer
        coalescer.run { [self] in
            let currentKeys = Array(loads.keys.filter { $0.accountId == accountId })
            for key in currentKeys {
                guard !Task.isCancelled else { return }
                await load(accountId: key.accountId, messageId: key.messageId)
            }
        }
    }

    @concurrent private nonisolated static func decodeAndReduceOffMain(
        _ json: String, initial: BotConfigReducedState, lastSerial: Int
    ) async -> (state: BotConfigReducedState, lastSerial: Int) {
        BotConfigReducer.decodeAndReduceIncremental(json: json, initial: initial, lastSerial: lastSerial)
    }
}
