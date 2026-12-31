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
}
