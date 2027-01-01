import Foundation
import Observation

/// Lightweight, synchronous per-profile index recording whether a profile has any bots or bot chats.
/// Persisted in `UserDefaults` so frame 0 and launch paths can avoid bot work for human-only profiles.
@MainActor @Observable final class BotProfileIndex {
    static let shared = BotProfileIndex()

    private static let profilesDefaultsKey = "digues.bots.profilesWithBots.v1"
    private static let botChatsDefaultsKey = "digues.bots.botChats.v1"

    private var profilesWithBots: Set<Int> = []
    private var botChats: Set<PresenceStore.ChatKey> = []
    private(set) var revision = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let savedProfiles = defaults.array(forKey: Self.profilesDefaultsKey) as? [Int] {
            profilesWithBots = Set(savedProfiles)
        }
        if let savedChats = defaults.stringArray(forKey: Self.botChatsDefaultsKey) {
            for raw in savedChats {
                let parts = raw.split(separator: ":")
                if parts.count == 2, let accountId = Int(parts[0]), let chatId = Int(parts[1]) {
                    let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
                    botChats.insert(key)
                    profilesWithBots.insert(accountId)
                }
            }
        }
    }

    /// Synchronous check used at startup and frame 0.
    func hasBots(accountId: Int) -> Bool {
        profilesWithBots.contains(accountId)
    }

    func isKnownBotChat(accountId: Int, chatId: Int) -> Bool {
        botChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
    }

    func markHasBots(accountId: Int) {
        guard profilesWithBots.insert(accountId).inserted else { return }
        persistProfiles()
        revision &+= 1
    }

    func markBotChat(accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        let insertedChat = botChats.insert(key).inserted
        let insertedProfile = profilesWithBots.insert(accountId).inserted
        if insertedChat { persistBotChats() }
        if insertedProfile { persistProfiles() }
        if insertedChat || insertedProfile { revision &+= 1 }
    }

    func forget(accountId: Int) {
        let removedProfile = profilesWithBots.remove(accountId) != nil
        let beforeChats = botChats.count
        botChats = botChats.filter { $0.accountId != accountId }
        let removedChats = botChats.count != beforeChats
        if removedProfile { persistProfiles() }
        if removedChats { persistBotChats() }
        if removedProfile || removedChats { revision &+= 1 }
    }

    private func persistProfiles() {
        defaults.set(profilesWithBots.sorted(), forKey: Self.profilesDefaultsKey)
    }

    private func persistBotChats() {
        defaults.set(botChats.map(\.storageKey).sorted(), forKey: Self.botChatsDefaultsKey)
    }
}
