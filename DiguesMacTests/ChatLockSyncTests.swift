import Foundation
import Testing

@testable import Digues

@MainActor
struct ChatLockSyncTests {
    @Test func stableKeysNormalizeAndDistinguishChatTypes() {
        #expect(
            ChatLockSyncStore.stableChatKey(
                chatType: "Single", name: "Saved Messages", isSelfTalk: true, isDeviceTalk: false, peerAddress: nil)
                == "self")
        #expect(
            ChatLockSyncStore.stableChatKey(
                chatType: "Single", name: "Device Messages", isSelfTalk: false, isDeviceTalk: true, peerAddress: nil)
                == "device")
        #expect(
            ChatLockSyncStore.stableChatKey(
                chatType: "Single", name: "Alice", isSelfTalk: false, isDeviceTalk: false,
                peerAddress: "  Alice@Example.COM ")
                == "single:alice@example.com")
        #expect(
            ChatLockSyncStore.stableChatKey(
                chatType: "Group", name: "  Family Chat ", isSelfTalk: false, isDeviceTalk: false, peerAddress: nil)
                == "group:family chat")
    }

    @Test func hashedKeysAreOpaqueAndScopedToProfile() {
        let key = "single:alice@example.com"
        let hashA = ChatLockSyncStore.hashedChatKey(profileAddress: "me@a.test", rawChatKey: key)
        let hashB = ChatLockSyncStore.hashedChatKey(profileAddress: "me@b.test", rawChatKey: key)
        let hashANormalized = ChatLockSyncStore.hashedChatKey(profileAddress: "  ME@A.TEST ", rawChatKey: key)

        #expect(hashA == hashANormalized)
        #expect(hashA != hashB)
        #expect(hashA.count == 64)
        #expect(!hashA.contains("alice"))
        #expect(!hashA.contains("example"))
    }

    @Test func foldAndApplyPreservesUnknownHashesAndDoesNotUnlockRenamedGroups() throws {
        let suiteName = "ChatLockSyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("chatlock-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ChatLockSyncStore(
            accountId: 7,
            profileAddress: "marc@example.org",
            defaults: defaults,
            lockDefaults: defaults,
            localDirectory: tempDir,
            cloudDirectoryProvider: { nil })

        let hash1 = ChatLockSyncStore.hashedChatKey(profileAddress: "marc@example.org", rawChatKey: "single:a@b.c")
        let hash2 = ChatLockSyncStore.hashedChatKey(profileAddress: "marc@example.org", rawChatKey: "group:team")
        let renamedGroupHash = ChatLockSyncStore.hashedChatKey(
            profileAddress: "marc@example.org", rawChatKey: "group:team renamed")
        let unknownRemoteHash = ChatLockSyncStore.hashedChatKey(
            profileAddress: "marc@example.org", rawChatKey: "single:other@device.org")

        // Locally lock chat 30 (a group whose name will differ from the remote snapshot).
        ChatLockPreferences.setLocked(true, accountId: 7, chatId: 30, in: defaults)

        let t1 = Date(timeIntervalSince1970: 2000)
        let remote = ChatLockSyncSnapshot(
            updatedAt: t1,
            entries: [
                hash1: ChatLockSyncEntry(locked: true, overrideLevel: .message, updatedAt: t1),
                unknownRemoteHash: ChatLockSyncEntry(locked: true, overrideLevel: .name, updatedAt: t1),
            ],
            defaultNotificationLevel: .hidden,
            defaultNotificationUpdatedAt: t1
        )

        let newlyLocked = store.applySnapshot(remote, chatHashes: [10: hash1, 20: hash2, 30: renamedGroupHash])
        #expect(newlyLocked == [10])
        #expect(ChatLockPreferences.isLocked(accountId: 7, chatId: 10, in: defaults))
        #expect(!ChatLockPreferences.isLocked(accountId: 7, chatId: 20, in: defaults))
        // Chat 30 was not in remote.entries (e.g. group renamed) -> must stay locked!
        #expect(ChatLockPreferences.isLocked(accountId: 7, chatId: 30, in: defaults))
        #expect(ChatLockPreferences.defaultNotificationLevel(in: defaults) == .hidden)
        #expect(ChatLockPreferences.notificationOverride(accountId: 7, chatId: 10, in: defaults) == .message)

        // Unlock chat 10 locally and lock chat 20 -> produces an explicit tombstone for hash1 and preserves unknownRemoteHash.
        ChatLockPreferences.setLocked(false, accountId: 7, chatId: 10, in: defaults)
        ChatLockPreferences.setLocked(true, accountId: 7, chatId: 20, in: defaults)
        ChatLockPreferences.setNotificationOverride(.name, accountId: 7, chatId: 20, in: defaults)

        let t2 = Date(timeIntervalSince1970: 3000)
        let folded = store.foldLocalPreferences(chatHashes: [10: hash1, 20: hash2], now: t2)
        #expect(folded.entries[hash1]?.locked == false)
        #expect(folded.entries[hash1]?.updatedAt == t2)
        #expect(folded.entries[hash2]?.locked == true)
        #expect(folded.entries[hash2]?.overrideLevel == .name)
        #expect(folded.entries[unknownRemoteHash]?.locked == true)
    }

    @Test func mergeCombinesConcurrentLocksAcrossDevicesAndHonorsNewerTombstones() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)

        let deviceA = ChatLockSyncSnapshot(
            updatedAt: t2,
            entries: [
                "chatA": ChatLockSyncEntry(locked: true, overrideLevel: .hidden, updatedAt: t2),
                "chatShared": ChatLockSyncEntry(locked: true, overrideLevel: nil, updatedAt: t1),
            ],
            defaultNotificationLevel: .name,
            defaultNotificationUpdatedAt: t1
        )
        let deviceB = ChatLockSyncSnapshot(
            updatedAt: t3,
            entries: [
                "chatB": ChatLockSyncEntry(locked: true, overrideLevel: .message, updatedAt: t2),
                "chatShared": ChatLockSyncEntry(locked: false, overrideLevel: nil, updatedAt: t3),
            ],
            defaultNotificationLevel: .hidden,
            defaultNotificationUpdatedAt: t3
        )

        let result = ChatLockSyncStore.merge(local: deviceA, remote: deviceB)
        #expect(result.needsPush == true)
        #expect(result.remoteHadNewer == true)
        #expect(result.merged.entries["chatA"]?.locked == true)
        #expect(result.merged.entries["chatB"]?.locked == true)
        #expect(result.merged.entries["chatShared"]?.locked == false)
        #expect(result.merged.defaultNotificationLevel == .hidden)
    }

    @Test func macPrivacyCoverTracksOpenLockedChats() {
        MacPrivacyCover.clearOpenLockedChats()
        #expect(!MacPrivacyCover.hasOpenLockedChat)
        MacPrivacyCover.markLockedChatOpen(accountId: 1, chatId: 42)
        #expect(MacPrivacyCover.hasOpenLockedChat)
        MacPrivacyCover.unmarkLockedChat(accountId: 1, chatId: 42)
        #expect(!MacPrivacyCover.hasOpenLockedChat)
    }

    @Test func macChatLockTimeoutDefaultsToFifteenMinutesAndPersists() throws {
        let suiteName = "MacChatLockTimeoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(MacChatLockTimeout.stored(in: defaults) == .fifteenMinutes)
        let session = MacChatLockSession(defaults: defaults)
        #expect(session.timeout == .fifteenMinutes)

        session.timeout = .fiveMinutes
        #expect(MacChatLockTimeout.stored(in: defaults) == .fiveMinutes)

        let reloaded = MacChatLockSession(defaults: defaults)
        #expect(reloaded.timeout == .fiveMinutes)
    }

    @Test func macChatLockSessionUnlocksPerAccountAndLocksManually() throws {
        let suiteName = "MacChatLockSessionAccountTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        let current = Date(timeIntervalSince1970: 1000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        var lockCount = 0
        session.addLockObserver { lockCount += 1 }

        #expect(!session.isUnlocked(accountId: 1))
        session.unlock(accountId: 1)
        #expect(session.isUnlocked(accountId: 1))
        #expect(!session.isUnlocked(accountId: 2))

        // Switching to another profile isolates unlock state to the new account.
        session.unlock(accountId: 2)
        #expect(!session.isUnlocked(accountId: 1))
        #expect(session.isUnlocked(accountId: 2))

        session.lock()
        #expect(!session.isUnlocked(accountId: 2))
        #expect(lockCount == 1)

        // Idempotent lock does not fire callbacks again.
        session.lock()
        #expect(lockCount == 1)
    }

    @Test func macChatLockSessionExpiresDeterministicallyAndFiresCallback() async throws {
        let suiteName = "MacChatLockSessionExpiryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        var current = Date(timeIntervalSince1970: 1000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        session.timeout = .oneMinute

        var lockedContinuation: CheckedContinuation<Void, Never>?
        session.addLockObserver {
            lockedContinuation?.resume()
            lockedContinuation = nil
        }

        session.unlock(accountId: 7)
        await sleeper.waitForCallCount(1)
        #expect(sleeper.delays == [60])
        #expect(session.isUnlocked(accountId: 7))

        current = current.addingTimeInterval(60)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lockedContinuation = continuation
            sleeper.resumeLatest()
        }

        #expect(!session.isUnlocked(accountId: 7))
        #expect(session.unlockedAccountId == nil)
    }

    @Test func macChatLockSessionActivityExtendsDeadlineAndThrottlesReschedule() async throws {
        let suiteName = "MacChatLockSessionActivityTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        var current = Date(timeIntervalSince1970: 1000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        session.timeout = .oneMinute

        session.unlock(accountId: 3)
        await sleeper.waitForCallCount(1)
        #expect(sleeper.delays == [60])

        // Within the 2-second throttle window: deadline extends, but no new sleep task is churned.
        current = current.addingTimeInterval(1)
        session.recordActivity(accountId: 3)
        #expect(sleeper.delays.count == 1)

        // Past the 2-second throttle window: reschedules a fresh 60s timer from t=30 (expires at t=90).
        current = current.addingTimeInterval(29)
        session.recordActivity(accountId: 3)
        await sleeper.waitForCallCount(2)
        #expect(sleeper.delays == [60, 60])

        current = Date(timeIntervalSince1970: 1089)
        #expect(session.isUnlocked(accountId: 3))

        var lockedContinuation: CheckedContinuation<Void, Never>?
        session.addLockObserver {
            lockedContinuation?.resume()
            lockedContinuation = nil
        }
        current = Date(timeIntervalSince1970: 1090)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lockedContinuation = continuation
            sleeper.resumeLatest()
        }
        #expect(!session.isUnlocked(accountId: 3))
    }

    @Test func macChatLockSessionRecordActivityPastExpiryLocksAndReturnsFalse() async throws {
        let suiteName = "MacChatLockSessionRecordActivityExpiryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        var current = Date(timeIntervalSince1970: 1000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        session.timeout = .oneMinute
        var lockCount = 0
        session.addLockObserver { lockCount += 1 }

        #expect(!session.recordActivity(accountId: 5))

        session.unlock(accountId: 5)
        await sleeper.waitForCallCount(1)
        #expect(session.recordActivity(accountId: 5))
        #expect(!session.recordActivity(accountId: 99))

        // Advance past expiresAt before the timer fires: recordActivity must lock synchronously and return false.
        current = current.addingTimeInterval(60)
        #expect(!session.recordActivity(accountId: 5))
        #expect(!session.isUnlocked(accountId: 5))
        #expect(session.unlockedAccountId == nil)
        #expect(lockCount == 1)
    }

    @Test func macChatLockSessionChangingTimeoutReschedulesOrLocksImmediately() async throws {
        let suiteName = "MacChatLockSessionTimeoutChangeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        var current = Date(timeIntervalSince1970: 2000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        var lockCount = 0
        session.addLockObserver { lockCount += 1 }

        // Unlocked at t=0 with 15m -> at t=30 switching to 1m keeps unlocked with 30s remaining.
        session.unlock(accountId: 1)
        await sleeper.waitForCallCount(1)
        current = current.addingTimeInterval(30)
        session.timeout = .oneMinute
        await sleeper.waitForCallCount(2)
        #expect(session.isUnlocked(accountId: 1))
        #expect(sleeper.delays.last == 30)
        #expect(lockCount == 0)

        // Switching to a shorter duration that already elapsed locks immediately.
        session.timeout = .fifteenMinutes
        await sleeper.waitForCallCount(3)
        current = current.addingTimeInterval(90)  // t=120 since last activity at t=0
        session.timeout = .oneMinute
        #expect(!session.isUnlocked(accountId: 1))
        #expect(lockCount == 1)

        // Switching to .immediately locks immediately and prevents new unlock sessions.
        session.timeout = .fiveMinutes
        session.unlock(accountId: 1)
        #expect(session.isUnlocked(accountId: 1))
        session.timeout = .immediately
        #expect(!session.isUnlocked(accountId: 1))
        #expect(lockCount == 2)

        session.unlock(accountId: 1)
        #expect(!session.isUnlocked(accountId: 1))
    }

    @Test func macChatLockSessionExtendingTimeoutAfterExpiryLocksInsteadOfReviving() async throws {
        let suiteName = "MacChatLockSessionExpiredExtendTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        var current = Date(timeIntervalSince1970: 2000)
        let session = MacChatLockSession(defaults: defaults, now: { current }, sleep: sleeper.sleep)
        session.timeout = .oneMinute
        var lockCount = 0
        session.addLockObserver { lockCount += 1 }

        session.unlock(accountId: 1)
        await sleeper.waitForCallCount(1)

        // Advance past the original 60s deadline before the timer wakes, then extend the timeout.
        current = current.addingTimeInterval(120)
        session.timeout = .fifteenMinutes

        #expect(!session.isUnlocked(accountId: 1))
        #expect(session.unlockedAccountId == nil)
        #expect(lockCount == 1)
    }

    @Test func macChatLockSessionLockGenerationIncrementsOnEveryLock() throws {
        let suiteName = "MacChatLockSessionGenerationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        let session = MacChatLockSession(defaults: defaults, now: { Date(timeIntervalSince1970: 1000) }, sleep: sleeper.sleep)
        let initial = session.lockGeneration

        // Even while locked, lock() advances lockGeneration so in-flight auth prompts can detect a hard lock.
        session.lock()
        #expect(session.lockGeneration == initial + 1)

        session.unlock(accountId: 4)
        #expect(session.lockGeneration == initial + 1)

        session.lock()
        #expect(session.lockGeneration == initial + 2)
    }

    @Test func macChatLockSessionDeinitCancelsPendingExpiryTaskWithoutLeakingSelf() async throws {
        let suiteName = "MacChatLockSessionDeinitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sleeper = TestLockSleeper()
        weak var weakSession: MacChatLockSession?

        do {
            let session = MacChatLockSession(
                defaults: defaults, now: { Date(timeIntervalSince1970: 1000) }, sleep: sleeper.sleep)
            weakSession = session
            session.timeout = .fiveMinutes
            session.unlock(accountId: 9)
            await sleeper.waitForCallCount(1)
        }

        #expect(weakSession == nil)
        await sleeper.waitForCancelCount(1)
        #expect(sleeper.cancelledCount == 1)
    }
}

@MainActor
private final class TestLockSleeper {
    private(set) var delays: [TimeInterval] = []
    private(set) var cancelledCount = 0
    private var continuations: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var latestId: UUID?
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func sleep(_ delay: TimeInterval) async throws {
        let id = UUID()
        delays.append(delay)
        latestId = id
        let ready = waiters.filter { delays.count >= $0.target }
        waiters.removeAll { delays.count >= $0.target }
        for waiter in ready { waiter.continuation.resume() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    cancelledCount += 1
                    notifyCancelWaiters()
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuations[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let continuation = self.continuations.removeValue(forKey: id) else { return }
                self.cancelledCount += 1
                self.notifyCancelWaiters()
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func waitForCallCount(_ count: Int) async {
        if delays.count >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }

    func waitForCancelCount(_ count: Int) async {
        if cancelledCount >= count { return }
        await withCheckedContinuation { continuation in
            cancelWaiters.append((count, continuation))
        }
    }

    private func notifyCancelWaiters() {
        let ready = cancelWaiters.filter { cancelledCount >= $0.target }
        cancelWaiters.removeAll { cancelledCount >= $0.target }
        for waiter in ready { waiter.continuation.resume() }
    }

    func resumeLatest() {
        guard let latestId, let continuation = continuations.removeValue(forKey: latestId) else { return }
        continuation.resume()
    }
}
