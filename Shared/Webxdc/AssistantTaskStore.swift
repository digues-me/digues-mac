import Chatmail
import Foundation
import Observation

/// Loads, caches, and updates `webxdc-native` `assistant-task` v1 cards and ephemeral `task_tick` frames.
@MainActor @Observable final class AssistantTaskStore {
    static let shared = AssistantTaskStore()

    nonisolated static let stopTimeoutSeconds: TimeInterval = 30

    private var states: [WebxdcStore.Key: AssistantTaskReducedState] = [:]
    private var completedLoads: Set<WebxdcStore.Key> = []
    private var chatByKey: [WebxdcStore.Key: Int] = [:]
    private var stopRequestedAt: [WebxdcStore.Key: Date] = [:]
    private var stopTimedOut: Set<WebxdcStore.Key> = []
    private(set) var revision = 0
    private var globalResetRevision = 0
    private var chatRevisions: [PresenceStore.ChatKey: Int] = [:]
    @ObservationIgnored private var lastSerials: [WebxdcStore.Key: Int] = [:]
    @ObservationIgnored private var attachGeneration = 0
    @ObservationIgnored private var accountGenerations: [Int: Int] = [:]
    @ObservationIgnored private var loads: [WebxdcStore.Key: Coalescer] = [:]
    @ObservationIgnored private var accountRefreshes: [Int: Coalescer] = [:]
    @ObservationIgnored private var advertisedKeys: Set<WebxdcStore.Key> = []
    @ObservationIgnored private var advertiseTasks: [WebxdcStore.Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var realtimeSeqBySid: [WebxdcStore.Key: [String: UInt32]] = [:]
    @ObservationIgnored private var stopResetTasks: [WebxdcStore.Key: Task<Void, Never>] = [:]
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
        attachGeneration &+= 1
        for task in stopResetTasks.values { task.cancel() }
        for task in advertiseTasks.values { task.cancel() }
        for coalescer in loads.values { coalescer.cancel() }
        for coalescer in accountRefreshes.values { coalescer.cancel() }
        states.removeAll()
        completedLoads.removeAll()
        chatByKey.removeAll()
        stopRequestedAt.removeAll()
        stopTimedOut.removeAll()
        loads.removeAll()
        accountRefreshes.removeAll()
        advertisedKeys.removeAll()
        advertiseTasks.removeAll()
        realtimeSeqBySid.removeAll()
        stopResetTasks.removeAll()
        lastSerials.removeAll()
        chatRevisions.removeAll()
        globalResetRevision &+= 1
        revision &+= 1
        self.client = client
        self.events = events
        token = events.register { [weak self] in self?.handle($0) }
    }

    func forget(accountId: Int) {
        accountGenerations[accountId, default: 0] &+= 1
        for (k, c) in loads where k.accountId == accountId { c.cancel() }
        accountRefreshes.removeValue(forKey: accountId)?.cancel()
        states = states.filter { $0.key.accountId != accountId }
        completedLoads = completedLoads.filter { $0.accountId != accountId }
        chatByKey = chatByKey.filter { $0.key.accountId != accountId }
        stopRequestedAt = stopRequestedAt.filter { $0.key.accountId != accountId }
        stopTimedOut = stopTimedOut.filter { $0.accountId != accountId }
        loads = loads.filter { $0.key.accountId != accountId }
        advertisedKeys = advertisedKeys.filter { $0.accountId != accountId }
        for (k, t) in advertiseTasks where k.accountId == accountId { t.cancel() }
        advertiseTasks = advertiseTasks.filter { $0.key.accountId != accountId }
        realtimeSeqBySid = realtimeSeqBySid.filter { $0.key.accountId != accountId }
        for (k, t) in stopResetTasks where k.accountId == accountId { t.cancel() }
        stopResetTasks = stopResetTasks.filter { $0.key.accountId != accountId }
        lastSerials = lastSerials.filter { $0.key.accountId != accountId }
        chatRevisions = chatRevisions.filter { $0.key.accountId != accountId }
        globalResetRevision &+= 1
        revision &+= 1
    }

    func revision(accountId: Int, chatId: Int) -> Int {
        globalResetRevision &+ (chatRevisions[PresenceStore.ChatKey(accountId: accountId, chatId: chatId)] ?? 0)
    }

    private func bumpRevision(accountId: Int, chatId: Int?) {
        revision &+= 1
        if let chatId {
            let chatKey = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
            chatRevisions[chatKey, default: 0] &+= 1
        } else {
            globalResetRevision &+= 1
        }
    }

    func hasCompletedLoad(accountId: Int, messageId: Int) -> Bool {
        completedLoads.contains(WebxdcStore.Key(accountId: accountId, messageId: messageId))
    }

    func state(accountId: Int, messageId: Int) -> AssistantTaskReducedState? {
        states[WebxdcStore.Key(accountId: accountId, messageId: messageId)]
    }

    func isStopPending(accountId: Int, messageId: Int) -> Bool {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let state = states[key], state.snapshot?.state.isActive == true else { return false }
        if stopTimedOut.contains(key) { return false }
        if let requestedAt = stopRequestedAt[key] {
            return Date.now.timeIntervalSince(requestedAt) < Self.stopTimeoutSeconds
        }
        return state.stopRequested
    }

    /// Number of active (non-terminal) `assistant-task` cards tracked in this chat.
    func activeTaskCount(accountId: Int, chatId: Int) -> Int {
        var count = 0
        for (key, state) in states where key.accountId == accountId && chatByKey[key] == chatId {
            if state.snapshot?.state.isActive == true { count += 1 }
        }
        return count
    }

    func load(accountId: Int, chatId: Int, messageId: Int, client: (any CoreClient)? = nil) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        chatByKey[key] = chatId
        let resolvedClient = client ?? self.client
        let startAttach = attachGeneration
        let startAcct = accountGenerations[accountId] ?? 0
        let coalescer =
            loads[key]
            ?? {
                let c = Coalescer()
                loads[key] = c
                return c
            }()
        await coalescer.run { [weak self] in
            await self?.fetchUpdates(
                accountId: accountId, chatId: chatId, messageId: messageId,
                startAttach: startAttach, startAcct: startAcct, client: resolvedClient)
        }.value
    }

    func requestStop(accountId: Int, messageId: Int) async {
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        guard let client,
            let current = states[key],
            let snap = current.snapshot,
            snap.state.isActive,
            snap.canStop
        else { return }

        let startAttach = attachGeneration
        let startAcct = accountGenerations[accountId] ?? 0
        stopTimedOut.remove(key)
        stopRequestedAt[key] = .now
        states[key] = AssistantTaskReducedState(
            snapshot: snap,
            stopRequested: true,
            liveSeq: current.liveSeq,
            liveStatusLine: current.liveStatusLine,
            livePhrases: current.livePhrases,
            liveProgress: current.liveProgress
        )
        bumpRevision(accountId: key.accountId, chatId: chatByKey[key])
        scheduleStopTimeout(for: key)

        let updateJSON = AssistantTaskModel.encodeStopUpdateJSON()
        do {
            _ = try await client.request(
                "send_webxdc_status_update", [accountId, messageId, updateJSON, nil as String?],
                as: CoreNull.self)
        } catch {
            guard attachGeneration == startAttach, (accountGenerations[accountId] ?? 0) == startAcct else { return }
            stopRequestedAt.removeValue(forKey: key)
            stopResetTasks[key]?.cancel()
            stopResetTasks.removeValue(forKey: key)
            if let cur = states[key], cur.snapshot?.state.isActive == true {
                states[key] = AssistantTaskReducedState(
                    snapshot: cur.snapshot,
                    stopRequested: false,
                    liveSeq: cur.liveSeq,
                    liveStatusLine: cur.liveStatusLine,
                    livePhrases: cur.livePhrases,
                    liveProgress: cur.liveProgress
                )
            }
            bumpRevision(accountId: key.accountId, chatId: chatByKey[key])
        }
    }

    private func scheduleStopTimeout(for key: WebxdcStore.Key) {
        let startAttach = attachGeneration
        let startAcct = accountGenerations[key.accountId] ?? 0
        stopResetTasks[key]?.cancel()
        stopResetTasks[key] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Self.stopTimeoutSeconds))
            } catch {
                return
            }
            guard let self, self.attachGeneration == startAttach,
                (self.accountGenerations[key.accountId] ?? 0) == startAcct
            else { return }
            if let cur = self.states[key], cur.snapshot?.state.isActive == true {
                self.stopRequestedAt.removeValue(forKey: key)
                self.stopTimedOut.insert(key)
                self.states[key] = AssistantTaskReducedState(
                    snapshot: cur.snapshot,
                    stopRequested: false,
                    liveSeq: cur.liveSeq,
                    liveStatusLine: cur.liveStatusLine,
                    livePhrases: cur.livePhrases,
                    liveProgress: cur.liveProgress
                )
                self.bumpRevision(accountId: key.accountId, chatId: self.chatByKey[key])
            }
        }
    }

    private func fetchUpdates(
        accountId: Int, chatId: Int, messageId: Int,
        startAttach: Int, startAcct: Int, client explicitClient: (any CoreClient)? = nil
    ) async {
        guard attachGeneration == startAttach, (accountGenerations[accountId] ?? 0) == startAcct,
            let client = explicitClient ?? self.client
        else { return }
        let key = WebxdcStore.Key(accountId: accountId, messageId: messageId)
        let sinceSerial = lastSerials[key] ?? 0
        let baselineState = sinceSerial > 0 ? states[key] : nil
        do {
            let raw = try await client.request(
                "get_webxdc_status_updates", [accountId, messageId, sinceSerial], as: String.self)
            guard attachGeneration == startAttach, (accountGenerations[accountId] ?? 0) == startAcct else { return }
            let parsed = await Self.parseAndReduce(raw, initial: baselineState, sinceSerial: sinceSerial)
            guard attachGeneration == startAttach, (accountGenerations[accountId] ?? 0) == startAcct else { return }
            let markedComplete = completedLoads.insert(key).inserted
            guard let parsed else {
                if markedComplete { bumpRevision(accountId: accountId, chatId: chatId) }
                return
            }
            if parsed.maxSerial > (lastSerials[key] ?? 0) {
                lastSerials[key] = parsed.maxSerial
            }
            let reduced = parsed.state
            guard let snap = reduced.snapshot else {
                if markedComplete { bumpRevision(accountId: accountId, chatId: chatId) }
                return
            }
            let prev = states[key]
            chatByKey[key] = chatId

            let effectiveStopRequested: Bool
            if snap.state.isTerminal {
                stopRequestedAt.removeValue(forKey: key)
                stopTimedOut.remove(key)
                stopResetTasks[key]?.cancel()
                stopResetTasks.removeValue(forKey: key)
                advertiseTasks[key]?.cancel()
                advertiseTasks.removeValue(forKey: key)
                advertisedKeys.remove(key)
                effectiveStopRequested = false
            } else if stopTimedOut.contains(key) {
                effectiveStopRequested = false
            } else if reduced.stopRequested || stopRequestedAt[key] != nil {
                if stopRequestedAt[key] == nil {
                    stopRequestedAt[key] = .now
                    scheduleStopTimeout(for: key)
                }
                effectiveStopRequested = true
            } else {
                effectiveStopRequested = false
            }

            // Discard stale realtime tick overlays whenever the durable snapshot advances past liveSeq.
            let keepLive = !snap.state.isTerminal && (prev?.liveSeq ?? 0) >= snap.seq
            let merged = AssistantTaskReducedState(
                snapshot: snap,
                stopRequested: effectiveStopRequested,
                liveSeq: keepLive ? prev?.liveSeq : nil,
                liveStatusLine: keepLive ? prev?.liveStatusLine : nil,
                livePhrases: keepLive ? prev?.livePhrases : nil,
                liveProgress: keepLive ? prev?.liveProgress : nil
            )
            if merged != prev || markedComplete {
                states[key] = merged
                bumpRevision(accountId: accountId, chatId: chatId)
            }
            if snap.state.isActive, advertisedKeys.insert(key).inserted {
                // Keep realtime advertisement off the preload critical path so first-frame waits stay fast.
                advertiseTasks[key]?.cancel()
                advertiseTasks[key] = Task { [weak self] in
                    defer { self?.advertiseTasks.removeValue(forKey: key) }
                    guard !Task.isCancelled, let self,
                        self.attachGeneration == startAttach,
                        (self.accountGenerations[accountId] ?? 0) == startAcct,
                        self.states[key]?.snapshot?.state.isActive == true
                    else { return }
                    do {
                        _ = try await client.request(
                            "send_webxdc_realtime_advertisement", [accountId, messageId], as: CoreNull.self)
                    } catch {
                        if self.attachGeneration == startAttach,
                            (self.accountGenerations[accountId] ?? 0) == startAcct
                        {
                            self.advertisedKeys.remove(key)
                        }
                    }
                }
            }
        } catch {
            // Keep last valid snapshot if fetch fails; mark load complete so pending filter doesn't hide the card forever.
            if attachGeneration == startAttach, (accountGenerations[accountId] ?? 0) == startAcct,
                completedLoads.insert(key).inserted
            {
                bumpRevision(accountId: accountId, chatId: chatId)
            }
        }
    }

    @concurrent private static func parseAndReduce(
        _ raw: String, initial: AssistantTaskReducedState?, sinceSerial: Int
    ) async -> (state: AssistantTaskReducedState, maxSerial: Int)? {
        guard let data = raw.data(using: .utf8),
            let updates = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }
        let state = AssistantTaskModel.reduce(updates, initial: initial)
        let maxSerial = AssistantTaskModel.maxSerial(in: updates, startingFrom: sinceSerial)
        return (state, maxSerial)
    }

    func handle(_ event: CoreEvent) {
        if event.kind == .overflow {
            for accountId in Set(chatByKey.keys.map(\.accountId)) {
                refreshAccount(accountId)
            }
            return
        }
        if event.kind == .unknown("WebxdcStatusUpdate") || event.kind == .msgsChanged {
            if let msgId = event.msgId, msgId > 0 {
                let key = WebxdcStore.Key(accountId: event.contextId, messageId: msgId)
                if let chatId = chatByKey[key] {
                    Task { [weak self] in
                        await self?.load(accountId: event.contextId, chatId: chatId, messageId: msgId)
                    }
                }
            } else {
                refreshAccount(event.contextId)
            }
            return
        }
        guard event.kind == .webxdcRealtimeData,
            let msgId = event.msgId,
            let data = event.realtimeData
        else { return }
        let key = WebxdcStore.Key(accountId: event.contextId, messageId: msgId)
        guard let current = states[key], current.snapshot?.state.isActive == true else { return }
        guard let frame = WebxdcRealtimeFrame.decodeControl(data) else { return }
        var seqMap = realtimeSeqBySid[key] ?? [:]
        if let prevSeq = seqMap[frame.sid], frame.seq <= prevSeq { return }
        guard let tick = AssistantTaskModel.parseTick(frame.body) else { return }
        seqMap[frame.sid] = frame.seq
        if seqMap.count > 16 { seqMap.removeAll() }
        realtimeSeqBySid[key] = seqMap
        let updated = AssistantTaskModel.applyTick(current, tick: tick)
        if updated != current {
            states[key] = updated
            bumpRevision(accountId: key.accountId, chatId: chatByKey[key])
        }
    }

    private func refreshAccount(_ accountId: Int) {
        let entries = chatByKey.filter { $0.key.accountId == accountId }
        guard !entries.isEmpty else { return }
        let coalescer = accountRefreshes[accountId] ?? Coalescer()
        accountRefreshes[accountId] = coalescer
        coalescer.run { [weak self] in
            guard let self else { return }
            let current = self.chatByKey.filter { $0.key.accountId == accountId }
            for (key, chatId) in current {
                guard !Task.isCancelled else { return }
                await self.load(accountId: key.accountId, chatId: chatId, messageId: key.messageId)
            }
        }
    }
}
