import AppKit

@MainActor
enum MacPrivacyCover {
    static let key = "hidesInAppSwitcher"
    private static var covers: [NSView] = []
    /// `"accountId:chatId"` keys for locked chats currently open in the main window.
    private static var openLockedChats: Set<String> = []

    static var hasOpenLockedChat: Bool { !openLockedChats.isEmpty }

    static func markLockedChatOpen(accountId: Int, chatId: Int) {
        openLockedChats.insert(ChatLockPreferences.chatKey(accountId: accountId, chatId: chatId))
    }

    static func unmarkLockedChat(accountId: Int, chatId: Int) {
        openLockedChats.remove(ChatLockPreferences.chatKey(accountId: accountId, chatId: chatId))
    }

    static func clearOpenLockedChats() {
        openLockedChats.removeAll()
    }

    private static var shouldCover: Bool {
        UserDefaults.standard.bool(forKey: key) || (hasOpenLockedChat && !DeviceOwner.isAuthenticating)
    }

    static func show() {
        guard shouldCover, covers.isEmpty else { return }
        for window in NSApp.windows where window.isVisible { cover(window) }
    }

    /// Covers a window that opens while the app is in the background, before it is ordered in.
    static func coverIfInactive(_ window: NSWindow) {
        guard shouldCover, !NSApp.isActive else { return }
        cover(window)
    }

    private static func cover(_ window: NSWindow) {
        guard let content = window.contentView, !covers.contains(where: { $0.superview === content }) else { return }
        let cover = NSVisualEffectView(frame: content.bounds)
        cover.material = .hudWindow
        cover.state = .active
        cover.blendingMode = .withinWindow
        cover.autoresizingMask = [.width, .height]
        content.addSubview(cover)
        covers.append(cover)
    }

    static func hide() {
        for cover in covers { cover.removeFromSuperview() }
        covers.removeAll()
    }
}

enum MacChatLockTimeout: String, CaseIterable, Sendable {
    case immediately
    case oneMinute
    case fiveMinutes
    case fifteenMinutes
    case oneHour

    static let defaultTimeout: MacChatLockTimeout = .fifteenMinutes
    static let defaultsKey = "macChatLockTimeout"

    var duration: TimeInterval {
        switch self {
        case .immediately: 0
        case .oneMinute: 60
        case .fiveMinutes: 5 * 60
        case .fifteenMinutes: 15 * 60
        case .oneHour: 60 * 60
        }
    }

    var localizedTitle: String {
        switch self {
        case .immediately: String(localized: "Immediately")
        case .oneMinute: String(localized: "1 Minute")
        case .fiveMinutes: String(localized: "5 Minutes")
        case .fifteenMinutes: String(localized: "15 Minutes")
        case .oneHour: String(localized: "1 Hour")
        }
    }

    static func stored(in defaults: UserDefaults = .standard) -> MacChatLockTimeout {
        defaults.string(forKey: defaultsKey).flatMap(Self.init) ?? defaultTimeout
    }
}

/// Session-based auto-lock manager for locked chats on Mac, scoped per profile (`accountId`).
@MainActor
final class MacChatLockSession {
    static let shared = MacChatLockSession()

    private let defaults: UserDefaults
    private let now: () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let rescheduleThrottle: TimeInterval

    private(set) var unlockedAccountId: Int?
    private(set) var lockGeneration: Int = 0
    private var expiresAt: Date?
    private var lastActivityAt: Date?
    private var lastScheduledAt: Date?
    private var expiryTask: Task<Void, Never>?
    private var expiryGeneration: UInt64 = 0

    private var stateObservers: [UUID: () -> Void] = [:]
    private var lockObservers: [UUID: () -> Void] = [:]

    var timeout: MacChatLockTimeout {
        didSet {
            guard timeout != oldValue else { return }
            defaults.set(timeout.rawValue, forKey: MacChatLockTimeout.defaultsKey)
            guard unlockedAccountId != nil else {
                notifyStateChanged()
                return
            }
            if timeout == .immediately {
                lock()
                return
            }
            let current = now()
            if let expiresAt, expiresAt <= current {
                lock()
                return
            }
            let anchor = lastActivityAt ?? current
            let newExpiresAt = anchor.addingTimeInterval(timeout.duration)
            if newExpiresAt <= current {
                lock()
            } else {
                expiresAt = newExpiresAt
                scheduleExpiry(from: current)
                notifyStateChanged()
            }
        }
    }

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        rescheduleThrottle: TimeInterval = 2,
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.defaults = defaults
        self.now = now
        self.rescheduleThrottle = rescheduleThrottle
        self.sleep = sleep
        self.timeout = MacChatLockTimeout.stored(in: defaults)
    }

    isolated deinit {
        expiryTask?.cancel()
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        stateObservers[id] = observer
        return id
    }

    func removeStateObserver(_ id: UUID) {
        stateObservers.removeValue(forKey: id)
    }

    @discardableResult
    func addLockObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        lockObservers[id] = observer
        return id
    }

    func removeLockObserver(_ id: UUID) {
        lockObservers.removeValue(forKey: id)
    }

    func isUnlocked(accountId: Int) -> Bool {
        guard unlockedAccountId == accountId, timeout != .immediately, let expiresAt else { return false }
        if expiresAt <= now() {
            lock()
            return false
        }
        return true
    }

    func unlock(accountId: Int) {
        guard timeout != .immediately else {
            if unlockedAccountId != nil { lock() }
            return
        }
        let current = now()
        unlockedAccountId = accountId
        lastActivityAt = current
        expiresAt = current.addingTimeInterval(timeout.duration)
        scheduleExpiry(from: current)
        notifyStateChanged()
    }

    @discardableResult
    func recordActivity(accountId: Int) -> Bool {
        guard unlockedAccountId == accountId, timeout != .immediately, let expiresAt else { return false }
        let current = now()
        if expiresAt <= current {
            lock()
            return false
        }
        lastActivityAt = current
        self.expiresAt = current.addingTimeInterval(timeout.duration)
        if let lastScheduledAt, current.timeIntervalSince(lastScheduledAt) < rescheduleThrottle {
            return true
        }
        scheduleExpiry(from: current)
        return unlockedAccountId == accountId
    }

    func lock() {
        let wasUnlocked = unlockedAccountId != nil
        lockGeneration &+= 1
        expiryTask?.cancel()
        expiryTask = nil
        expiryGeneration &+= 1
        unlockedAccountId = nil
        expiresAt = nil
        lastActivityAt = nil
        lastScheduledAt = nil
        guard wasUnlocked else { return }
        for observer in Array(lockObservers.values) { observer() }
        notifyStateChanged()
    }

    private func scheduleExpiry(from current: Date) {
        expiryTask?.cancel()
        expiryGeneration &+= 1
        let generation = expiryGeneration
        guard let expiresAt else {
            expiryTask = nil
            lastScheduledAt = nil
            return
        }
        let delay = expiresAt.timeIntervalSince(current)
        guard delay > 0 else {
            expiryTask = nil
            lastScheduledAt = nil
            lock()
            return
        }
        lastScheduledAt = current
        let sleep = self.sleep
        expiryTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.expiryGeneration == generation else { return }
            guard let target = self.expiresAt else { return }
            let remaining = target.timeIntervalSince(self.now())
            if remaining > 0 {
                self.scheduleExpiry(from: self.now())
            } else {
                self.lock()
            }
        }
    }

    private func notifyStateChanged() {
        for observer in Array(stateObservers.values) { observer() }
    }
}
