import Chatmail
import Foundation
import Observation

/// Loads, caches, and submits `webxdc-native` `form` v1 cards over status updates without launching a WebView.
@MainActor @Observable final class FormStore {
    static let shared = FormStore()

    private static let maxTrackedCards = 64

    private var states: [WebxdcStore.Key: FormReducedState] = [:]
    private var drafts: [WebxdcStore.Key: [String: FormValue]] = [:]
    private var loadedKeys: Set<WebxdcStore.Key> = []
    private(set) var revision = 0

    func notifyExpiry() { revision &+= 1 }

    @ObservationIgnored private var accessOrder: [WebxdcStore.Key] = []
    @ObservationIgnored private var lastSerials: [WebxdcStore.Key: Int] = [:]
    @ObservationIgnored private var loads: [WebxdcStore.Key: Coalescer] = [:]
    @ObservationIgnored private var overflowRefreshTask: Task<Void, Never>?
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
        loadedKeys.removeAll()
        accessOrder.removeAll()
        lastSerials.removeAll()
        loads.removeAll()
        generations.removeAll()
        accountGenerations.removeAll()
        revision &+= 1
        self.client = client
        self.events = events
        token = events.register { [weak self] in self?.handle($0) }
    }

    func forget(accountId: Int) {
        accountGenerations[accountId, default: 0] += 1
        states = states.filter { $0.key.accountId != accountId }
        drafts = drafts.filter { $0.key.accountId != accountId }
        loadedKeys = loadedKeys.filter { $0.accountId != accountId }
        accessOrder.removeAll { $0.accountId == accountId }
        lastSerials = lastSerials.filter { $0.key.accountId != accountId }
        loads = loads.filter { $0.key.accountId != accountId }
        generations = generations.filter { $0.key.accountId != accountId }
        revision &+= 1
    }

    private func touch(_ key: WebxdcStore.Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
        while accessOrder.count > Self.maxTrackedCards {
            let evicted = accessOrder.removeFirst()
            states.removeValue(forKey: evicted)
            drafts.removeValue(forKey: evicted)
            loadedKeys.remove(evicted)
            lastSerials.removeValue(forKey: evicted)
            loads.removeValue(forKey: evicted)
            generations.removeValue(forKey: evicted)
        }
    }

    func state(accountId: Int, messageId: Int) -> FormReducedState? {
        states[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func hasCompletedLoad(accountId: Int, messageId: Int) -> Bool {
        loadedKeys.contains(WebxdcStore.Key(accountId: accountId, messageId: messageId))
    }

    func draft(accountId: Int, messageId: Int) -> [String: FormValue]? {
        drafts[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func saveDraft(_ values: [String: FormValue], accountId: Int, messageId: Int) {
        drafts[WebxdcStore.Key(accountId: accountId, messageId: messageId)] = values
    }

    func load(accountId: Int, messageId: Int, client overrideClient: (any CoreClient)? = nil) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let activeClient = overrideClient ?? client else { return }
        touch(key)
        let reload = loads[key] ?? Coalescer()
        loads[key] = reload
        await reload.run { [self] in
            let startedGen = generations[key] ?? 0
            let startedAccountGen = accountGenerations[accountId] ?? 0
            let sinceSerial = lastSerials[key] ?? 0
            let baseState = sinceSerial > 0 ? (states[key] ?? .empty) : .empty
            guard loads[key] === reload, (accountGenerations[accountId] ?? 0) == startedAccountGen else { return }
            let json: String
            do {
                json = try await activeClient.request(
                    "get_webxdc_status_updates", [accountId, messageId, sinceSerial], as: String.self)
            } catch {
                // Keep last valid snapshot on transient fetch error.
                if loads[key] === reload, (generations[key] ?? 0) == startedGen,
                    (accountGenerations[accountId] ?? 0) == startedAccountGen,
                    loadedKeys.insert(key).inserted
                {
                    revision &+= 1
                }
                return
            }
            guard loads[key] === reload, (generations[key] ?? 0) == startedGen,
                (accountGenerations[accountId] ?? 0) == startedAccountGen
            else { return }
            let decoded = await Self.decodeAndReduceOffMain(json, initial: baseState, lastSerial: sinceSerial)
            guard loads[key] === reload, (generations[key] ?? 0) == startedGen,
                (accountGenerations[accountId] ?? 0) == startedAccountGen
            else { return }
            lastSerials[key] = decoded.lastSerial
            let insertedLoad = loadedKeys.insert(key).inserted
            if states[key] != decoded.state {
                states[key] = decoded.state
                if decoded.state.snapshot?.state.isTerminal == true {
                    drafts.removeValue(forKey: key)
                }
                revision &+= 1
            } else if insertedLoad {
                revision &+= 1
            }
        }.value
    }

    @discardableResult
    func submit(accountId: Int, messageId: Int, expectedSeq: Int, values: [String: FormValue]) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            snapshot.seq == expectedSeq,
            snapshot.state == .open,
            current.pendingAction == nil
        else { return false }

        if let expiresAt = snapshot.expiresAt, Int(Date().timeIntervalSince1970) >= expiresAt {
            return false
        }

        let raw = values.mapValues(\.jsonValue)
        guard let validated = FormModel.validateValues(raw, against: snapshot.fields) else { return false }
        let action = FormAction.submit(baseSeq: expectedSeq, values: validated)
        return await sendAction(action, key: key, client: client)
    }

    @discardableResult
    func dismiss(accountId: Int, messageId: Int, expectedSeq: Int? = nil) async -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snapshot = current.snapshot,
            expectedSeq == nil || snapshot.seq == expectedSeq,
            snapshot.state == .open,
            current.pendingAction == nil
        else { return false }

        let action = FormAction.dismiss(baseSeq: snapshot.seq)
        return await sendAction(action, key: key, client: client)
    }

    private func sendAction(
        _ action: FormAction,
        key: WebxdcStore.Key,
        client: any CoreClient
    ) async -> Bool {
        let env = FormModel.actionEnvelope(action)
        let body: [String: Any] = ["payload": env.payload, "summary": env.summary]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
            data.count <= 8_192,
            let serialized = String(data: data, encoding: .utf8)
        else { return false }

        do {
            _ = try await client.request(
                "send_webxdc_status_update", [key.accountId, key.messageId, serialized, env.summary], as: CoreNull.self)
        } catch {
            // Core reports transport errors; next reload reconciles state.
            return false
        }
        await load(accountId: key.accountId, messageId: key.messageId)
        return true
    }

    func handle(_ event: CoreEvent) {
        if event.kind == .overflow {
            let keys = Array(Set(states.keys).union(loads.keys))
            guard !keys.isEmpty else { return }
            overflowRefreshTask?.cancel()
            overflowRefreshTask = Task { [weak self] in
                for key in keys {
                    guard let self, !Task.isCancelled else { return }
                    await self.load(accountId: key.accountId, messageId: key.messageId)
                }
            }
            return
        }
        guard event.kind == .unknown("WebxdcStatusUpdate") || event.kind == .msgsChanged,
            let msgId = event.msgId, msgId > 0
        else { return }
        let key = WebxdcStore.Key(accountId: event.contextId, messageId: msgId)
        guard loads[key] != nil || states[key] != nil else { return }
        Task { [weak self] in
            await self?.load(accountId: event.contextId, messageId: msgId)
        }
    }

    @concurrent private static func decodeAndReduceOffMain(
        _ raw: String,
        initial: FormReducedState,
        lastSerial: Int
    ) async -> (state: FormReducedState, lastSerial: Int) {
        guard let data = raw.data(using: .utf8),
            let updates = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return (initial, lastSerial)
        }
        var maxSerial = lastSerial
        for u in updates {
            if let s = u["serial"] as? Int, s > maxSerial { maxSerial = s }
        }
        return (FormModel.reduce(updates, initial: initial), maxSerial)
    }
}
