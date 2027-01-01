import Chatmail
import Foundation
import Observation

/// Loads, caches, and updates `webxdc-native` `ask` v1 cards directly through core RPC without launching a WebView.
@MainActor @Observable final class AskStore {
    static let shared = AskStore()

    private static let maxTrackedCards = 64

    private var states: [WebxdcStore.Key: AskReducedState] = [:]
    private var drafts: [WebxdcStore.Key: AskDraft] = [:]
    private var errors: [WebxdcStore.Key: String] = [:]
    private var expandedDetails: Set<String> = []
    private var expandedResolvedCards: Set<WebxdcStore.Key> = []
    private var loadedKeys: Set<WebxdcStore.Key> = []
    private(set) var revision = 0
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
        states.removeAll()
        drafts.removeAll()
        errors.removeAll()
        expandedDetails.removeAll()
        expandedResolvedCards.removeAll()
        loadedKeys.removeAll()
        revision &+= 1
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
        states = states.filter { $0.key.accountId != accountId }
        drafts = drafts.filter { $0.key.accountId != accountId }
        errors = errors.filter { $0.key.accountId != accountId }
        let prefix = "\(accountId):"
        expandedDetails = expandedDetails.filter { !$0.hasPrefix(prefix) }
        expandedResolvedCards = expandedResolvedCards.filter { $0.accountId != accountId }
        loadedKeys = loadedKeys.filter { $0.accountId != accountId }
        revision &+= 1
        lastSerials = lastSerials.filter { $0.key.accountId != accountId }
        accessOrder.removeAll { $0.accountId == accountId }
        loads = loads.filter { $0.key.accountId != accountId }
        generations = generations.filter { $0.key.accountId != accountId }
        accountRefreshes[accountId] = nil
    }

    private func touch(_ key: WebxdcStore.Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
        while accessOrder.count > Self.maxTrackedCards,
            let evictIndex = accessOrder.firstIndex(where: { candidate in
                candidate != key && drafts[candidate] == nil && states[candidate]?.pendingAction == nil
            })
        {
            let evicted = accessOrder.remove(at: evictIndex)
            states.removeValue(forKey: evicted)
            errors.removeValue(forKey: evicted)
            expandedResolvedCards.remove(evicted)
            loadedKeys.remove(evicted)
            let evictedPrefix = "\(evicted.accountId):\(evicted.messageId):"
            expandedDetails = expandedDetails.filter { !$0.hasPrefix(evictedPrefix) }
            lastSerials.removeValue(forKey: evicted)
            loads.removeValue(forKey: evicted)
            generations.removeValue(forKey: evicted)
        }
    }

    func state(accountId: Int, messageId: Int) -> AskReducedState? {
        states[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func hasCompletedLoad(accountId: Int, messageId: Int) -> Bool {
        loadedKeys.contains(WebxdcStore.Key(accountId: accountId, messageId: messageId))
    }

    func errorMessage(accountId: Int, messageId: Int) -> String? {
        errors[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func isDetailsExpanded(accountId: Int, messageId: Int, detailKey: String = "root") -> Bool {
        expandedDetails.contains("\(accountId):\(messageId):\(detailKey)")
    }

    func expandedDetailKeys(accountId: Int, messageId: Int) -> Set<String> {
        let prefix = "\(accountId):\(messageId):"
        return Set(expandedDetails.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil })
    }

    func toggleDetailsExpanded(accountId: Int, messageId: Int, detailKey: String = "root") {
        let id = "\(accountId):\(messageId):\(detailKey)"
        if expandedDetails.contains(id) {
            expandedDetails.remove(id)
        } else {
            expandedDetails.insert(id)
        }
    }

    func isResolvedCardExpanded(accountId: Int, messageId: Int) -> Bool {
        expandedResolvedCards.contains(WebxdcStore.Key(accountId: accountId, messageId: messageId))
    }

    func toggleResolvedCardExpanded(accountId: Int, messageId: Int) {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if expandedResolvedCards.contains(key) {
            expandedResolvedCards.remove(key)
        } else {
            expandedResolvedCards.insert(key)
        }
    }

    func draft(accountId: Int, messageId: Int, seq: Int) -> AskDraft {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if let existing = drafts[key], existing.seq == seq {
            return existing
        }
        return AskDraft(seq: seq)
    }

    func setDraft(_ draft: AskDraft, accountId: Int, messageId: Int) {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        if let currentSeq = states[key]?.snapshot?.seq, draft.seq != currentSeq {
            return
        }
        drafts[key] = draft
        errors[key] = nil
    }

    func load(accountId: Int, messageId: Int, client overrideClient: (any CoreClient)? = nil) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let activeClient = overrideClient ?? client else { return }
        touch(key)
        let reload = loads[key] ?? Coalescer()
        loads[key] = reload
        await reload.run { [self] in
            let startedGen = generations[key] ?? 0
            let sinceSerial = lastSerials[key] ?? 0
            let baseState = sinceSerial > 0 ? (states[key] ?? .empty) : .empty
            guard loads[key] === reload else { return }
            let json: String
            do {
                json = try await activeClient.request(
                    "get_webxdc_status_updates", [accountId, messageId, sinceSerial], as: String.self)
            } catch {
                // Mark load complete on error so pending filter falls back instead of hiding the card forever.
                if loads[key] === reload, (generations[key] ?? 0) == startedGen, loadedKeys.insert(key).inserted {
                    revision &+= 1
                }
                return
            }
            guard loads[key] === reload, (generations[key] ?? 0) == startedGen else { return }
            let result = await Self.decodeAndReduceOffMain(json, initial: baseState, lastSerial: sinceSerial)
            guard loads[key] === reload, (generations[key] ?? 0) == startedGen else { return }
            lastSerials[key] = result.lastSerial
            let insertedLoad = loadedKeys.insert(key).inserted
            if states[key] != result.state {
                states[key] = result.state
                revision &+= 1
            } else if insertedLoad {
                revision &+= 1
            }
            if let nextSeq = result.state.snapshot?.seq, let existing = drafts[key], existing.seq != nextSeq {
                drafts[key] = nil
            }
        }.value
    }

    @discardableResult
    func submitAnswer(
        accountId: Int, messageId: Int, expectedSeq: Int, options: [String], text: String? = nil
    ) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            snapshot.seq == expectedSeq,
            snapshot.state == .open,
            current.pendingAction == nil
        else { return false }

        guard let encoded = AskReducer.encodeAnswer(options: options, text: text, snapshot: snapshot) else {
            errors[key] = String(localized: "Reply is too long to send")
            return false
        }

        return await sendEncodedAction(encoded, key: key, current: current, snapshot: snapshot, client: client)
    }

    @discardableResult
    func submitBatchAnswer(
        accountId: Int, messageId: Int, expectedSeq: Int, answers: [AskBatchAnswer]
    ) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            snapshot.seq == expectedSeq,
            snapshot.state == .open,
            current.pendingAction == nil
        else { return false }

        guard let encoded = AskReducer.encodeBatchAnswer(answers: answers, snapshot: snapshot) else {
            errors[key] = String(localized: "Reply is too long to send")
            return false
        }

        return await sendEncodedAction(encoded, key: key, current: current, snapshot: snapshot, client: client)
    }

    @discardableResult
    func dismiss(accountId: Int, messageId: Int, expectedSeq: Int) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            snapshot.seq == expectedSeq,
            snapshot.state == .open,
            current.pendingAction == nil,
            let encoded = AskReducer.encodeDismiss(snapshot: snapshot)
        else { return false }

        return await sendEncodedAction(encoded, key: key, current: current, snapshot: snapshot, client: client)
    }

    private func sendEncodedAction(
        _ encoded: (action: AskPendingAction, json: String),
        key: WebxdcStore.Key,
        current: AskReducedState,
        snapshot: AskSnapshot,
        client: any CoreClient
    ) async -> Bool {
        errors[key] = nil
        let submitGen = (generations[key] ?? 0) + 1
        let startedAccountGen = accountGenerations[key.accountId] ?? 0
        generations[key] = submitGen
        states[key] = AskReducedState(snapshot: snapshot, pendingAction: encoded.action)
        revision &+= 1

        do {
            _ = try await client.request(
                "send_webxdc_status_update", [key.accountId, key.messageId, encoded.json, nil as String?],
                as: CoreNull.self)
            guard (accountGenerations[key.accountId] ?? 0) == startedAccountGen else { return true }
            drafts[key] = nil
            // Reconcile with core after sending in case a bot snapshot arrived concurrently.
            Task { await load(accountId: key.accountId, messageId: key.messageId) }
            return true
        } catch {
            guard (accountGenerations[key.accountId] ?? 0) == startedAccountGen else { return false }
            lastSerials[key] = 0
            if generations[key] == submitGen, states[key]?.pendingAction == encoded.action,
                states[key]?.snapshot == snapshot
            {
                states[key] = current
                revision &+= 1
            } else {
                Task { await load(accountId: key.accountId, messageId: key.messageId) }
            }
            errors[key] = error.localizedDescription
            return false
        }
    }

    @concurrent private nonisolated static func decodeAndReduceOffMain(
        _ json: String, initial: AskReducedState, lastSerial: Int
    ) async -> (state: AskReducedState, lastSerial: Int) {
        AskReducer.decodeAndReduceIncremental(json: json, initial: initial, lastSerial: lastSerial)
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
}
