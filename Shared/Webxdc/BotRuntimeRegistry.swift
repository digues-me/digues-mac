import Chatmail
import Foundation
import Observation

/// Lazily initialized per-profile bot subsystem holding handles to the bot card stores
/// and routing core events without registering per-store listeners at app launch.
@MainActor final class BotRuntime {
    let accountId: Int
    private var client: (any CoreClient)?

    private var askBound = false
    private var secretBound = false
    private var formBound = false
    private var botConfigBound = false
    private var assistantTaskBound = false

    init(accountId: Int, client: (any CoreClient)?) {
        self.accountId = accountId
        self.client = client
    }

    func updateClient(_ client: (any CoreClient)?) {
        self.client = client
        guard let client else { return }
        if askBound { AskStore.shared.bind(client: client) }
        if secretBound { SecretStore.shared.bind(client: client) }
        if formBound { FormStore.shared.bind(client: client) }
        if botConfigBound { BotConfigStore.shared.bind(client: client) }
        if assistantTaskBound { AssistantTaskStore.shared.bind(client: client) }
    }

    /// Ensures all bot card stores have a client reference before frame 0 or card loads.
    func bindCardStores() {
        guard let client else { return }
        if !askBound {
            AskStore.shared.bind(client: client)
            askBound = true
        }
        if !secretBound {
            SecretStore.shared.bind(client: client)
            secretBound = true
        }
        if !formBound {
            FormStore.shared.bind(client: client)
            formBound = true
        }
        if !botConfigBound {
            BotConfigStore.shared.bind(client: client)
            botConfigBound = true
        }
        if !assistantTaskBound {
            AssistantTaskStore.shared.bind(client: client)
            assistantTaskBound = true
        }
    }

    func handle(_ event: CoreEvent) {
        bindCardStores()
        switch event.kind {
        case .overflow:
            AskStore.shared.handle(event)
            SecretStore.shared.handle(event)
            FormStore.shared.handle(event)
            BotConfigStore.shared.handle(event)
            AssistantTaskStore.shared.handle(event)
        case .unknown("WebxdcStatusUpdate"), .msgsChanged:
            AskStore.shared.handle(event)
            SecretStore.shared.handle(event)
            FormStore.shared.handle(event)
            BotConfigStore.shared.handle(event)
            AssistantTaskStore.shared.handle(event)
        case .webxdcRealtimeData:
            AssistantTaskStore.shared.handle(event)
        default:
            break
        }
    }

    func forget() {
        AskStore.shared.forget(accountId: accountId)
        SecretStore.shared.forget(accountId: accountId)
        FormStore.shared.forget(accountId: accountId)
        BotConfigStore.shared.forget(accountId: accountId)
        AssistantTaskStore.shared.forget(accountId: accountId)
        BotAvatarStore.shared.forget(accountId: accountId)
        BotProfileIndex.shared.forget(accountId: accountId)
    }
}

/// Owns per-profile `BotRuntime` instances and a single lightweight `EventDispatcher` router.
/// Human-only profiles never instantiate a `BotRuntime` or bind bot card stores.
@MainActor @Observable final class BotRuntimeRegistry {
    static let shared = BotRuntimeRegistry()

    let profileIndex: BotProfileIndex
    private(set) var activeAccountIds: Set<Int> = []
    @ObservationIgnored private var runtimes: [Int: BotRuntime] = [:]
    @ObservationIgnored private var client: (any CoreClient)?
    @ObservationIgnored private var events: EventDispatcher?
    @ObservationIgnored private var token: UUID?

    init(profileIndex: BotProfileIndex = .shared) {
        self.profileIndex = profileIndex
    }

    /// Attaches one lightweight event router for the session. Idempotent for the same `EventDispatcher`.
    func attach(client: any CoreClient, events: EventDispatcher) {
        guard self.events !== events else {
            self.client = client
            for runtime in runtimes.values {
                runtime.updateClient(client)
            }
            return
        }
        if let token { self.events?.unregister(token) }
        // Session restart resets in-memory runtimes only; never wipe persisted avatar caches or profile flags.
        runtimes.removeAll()
        activeAccountIds.removeAll()
        self.client = client
        self.events = events
        token = events.register { [weak self] in self?.route($0) }
    }

    /// Passive lookup that never creates a runtime or mutates `@Observable` state.
    func runtimeIfLoaded(accountId: Int) -> BotRuntime? {
        guard activeAccountIds.contains(accountId) else { return nil }
        return runtimes[accountId]
    }

    /// Creates and binds the profile's `BotRuntime` on demand, recording that this profile has bots.
    @discardableResult
    func ensureRuntime(accountId: Int, client overrideClient: (any CoreClient)? = nil) -> BotRuntime {
        if let existing = runtimes[accountId] {
            if let overrideClient { existing.updateClient(overrideClient) }
            existing.bindCardStores()
            return existing
        }
        profileIndex.markHasBots(accountId: accountId)
        let runtime = BotRuntime(accountId: accountId, client: overrideClient ?? client)
        runtime.bindCardStores()
        runtimes[accountId] = runtime
        activeAccountIds.insert(accountId)
        return runtime
    }

    /// Combined revision for bot card stores, returning `0` with zero store tracking when the profile has no runtime.
    func cardsRevision(accountId: Int, chatId: Int? = nil) -> Int {
        guard runtimeIfLoaded(accountId: accountId) != nil else { return 0 }
        var hasher = Hasher()
        hasher.combine(AskStore.shared.revision)
        hasher.combine(SecretStore.shared.revision)
        hasher.combine(FormStore.shared.revision)
        if let chatId {
            hasher.combine(AssistantTaskStore.shared.revision(accountId: accountId, chatId: chatId))
        } else {
            hasher.combine(AssistantTaskStore.shared.revision)
        }
        return hasher.finalize()
    }

    func forget(accountId: Int, clearSharedCaches: Bool = true) {
        let removed = runtimes.removeValue(forKey: accountId)
        activeAccountIds.remove(accountId)
        profileIndex.forget(accountId: accountId)
        guard clearSharedCaches else { return }
        if let removed {
            removed.forget()
        } else {
            // Still clear persisted avatar cache even if the runtime was never instantiated in this session.
            AskStore.shared.forget(accountId: accountId)
            SecretStore.shared.forget(accountId: accountId)
            FormStore.shared.forget(accountId: accountId)
            BotConfigStore.shared.forget(accountId: accountId)
            AssistantTaskStore.shared.forget(accountId: accountId)
            BotAvatarStore.shared.forget(accountId: accountId)
        }
    }

    func route(_ event: CoreEvent) {
        if event.kind == .overflow {
            // Shared stores already iterate over all tracked accounts on `.overflow`; dispatch once.
            guard let anyRuntime = runtimes.values.first else { return }
            anyRuntime.handle(event)
            return
        }
        switch event.kind {
        case .unknown("WebxdcStatusUpdate"), .msgsChanged, .webxdcRealtimeData:
            break
        default:
            return
        }
        if let runtime = runtimes[event.contextId] {
            runtime.handle(event)
            return
        }
        if profileIndex.hasBots(accountId: event.contextId) {
            let runtime = ensureRuntime(accountId: event.contextId)
            runtime.handle(event)
        }
    }
}
