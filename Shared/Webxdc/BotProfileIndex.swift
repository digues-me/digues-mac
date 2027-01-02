import Foundation
import Observation

/// Lightweight, synchronous per-profile index recording whether a profile has any bots or bot chats.
/// Persisted in `UserDefaults` so frame 0 and launch paths can avoid bot work for human-only profiles.
@MainActor @Observable final class BotProfileIndex {
    static let shared = BotProfileIndex()

    private static let profilesDefaultsKey = "digues.bots.profilesWithBots.v1"
    private static let botChatsDefaultsKey = "digues.bots.botChats.v1"
    private static let subbotChatsDefaultsKey = "digues.bots.subbotChats.v1"
    private static let revokedSubbotChatsDefaultsKey = "digues.bots.revokedSubbotChats.v1"

    private var profilesWithBots: Set<Int> = []
    private var botChats: Set<PresenceStore.ChatKey> = []
    private var subbotChats: Set<PresenceStore.ChatKey> = []
    private var revokedSubbotChats: Set<PresenceStore.ChatKey> = []
    private(set) var revision = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let savedProfiles = defaults.array(forKey: Self.profilesDefaultsKey) as? [Int] {
            profilesWithBots = Set(savedProfiles)
        }
        if let savedChats = defaults.stringArray(forKey: Self.botChatsDefaultsKey) {
            for raw in savedChats {
                if let key = Self.parseKey(raw) {
                    botChats.insert(key)
                    profilesWithBots.insert(key.accountId)
                }
            }
        }
        if let savedRevoked = defaults.stringArray(forKey: Self.revokedSubbotChatsDefaultsKey) {
            for raw in savedRevoked {
                if let key = Self.parseKey(raw) {
                    revokedSubbotChats.insert(key)
                }
            }
        }
        if let savedSubbots = defaults.stringArray(forKey: Self.subbotChatsDefaultsKey) {
            for raw in savedSubbots {
                if let key = Self.parseKey(raw), !revokedSubbotChats.contains(key) {
                    subbotChats.insert(key)
                    botChats.insert(key)
                    profilesWithBots.insert(key.accountId)
                }
            }
        }
    }

    private static func parseKey(_ raw: String) -> PresenceStore.ChatKey? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let accountId = Int(parts[0]), let chatId = Int(parts[1]) else { return nil }
        return PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
    }

    /// Synchronous check used at startup and frame 0.
    func hasBots(accountId: Int) -> Bool {
        profilesWithBots.contains(accountId)
    }

    func isKnownBotChat(accountId: Int, chatId: Int) -> Bool {
        botChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
    }

    /// True when this 2-member private bot group was explicitly declared as a subbot and never compromised by a 3rd member.
    func isKnownSubbotChat(accountId: Int, chatId: Int) -> Bool {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        return subbotChats.contains(key) && !revokedSubbotChats.contains(key)
    }

    func isRevokedSubbotChat(accountId: Int, chatId: Int) -> Bool {
        revokedSubbotChats.contains(PresenceStore.ChatKey(accountId: accountId, chatId: chatId))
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

    func markSubbotChat(accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        guard !revokedSubbotChats.contains(key) else { return }
        let insertedSubbot = subbotChats.insert(key).inserted
        let insertedChat = botChats.insert(key).inserted
        let insertedProfile = profilesWithBots.insert(accountId).inserted
        if insertedSubbot { persistSubbotChats() }
        if insertedChat { persistBotChats() }
        if insertedProfile { persistProfiles() }
        if insertedSubbot || insertedChat || insertedProfile { revision &+= 1 }
    }

    /// Irreversibly revokes subbot trust when a 3rd member joins (former members may retain history/anchors).
    func revokeSubbotChat(accountId: Int, chatId: Int) {
        let key = PresenceStore.ChatKey(accountId: accountId, chatId: chatId)
        let removedSubbot = subbotChats.remove(key) != nil
        let insertedRevoked = revokedSubbotChats.insert(key).inserted
        if removedSubbot { persistSubbotChats() }
        if insertedRevoked { persistRevokedSubbotChats() }
        if removedSubbot || insertedRevoked { revision &+= 1 }
    }

    func forget(accountId: Int) {
        let removedProfile = profilesWithBots.remove(accountId) != nil
        let beforeChats = botChats.count
        botChats = botChats.filter { $0.accountId != accountId }
        let removedChats = botChats.count != beforeChats
        let beforeSubbots = subbotChats.count
        subbotChats = subbotChats.filter { $0.accountId != accountId }
        let removedSubbots = subbotChats.count != beforeSubbots
        let beforeRevoked = revokedSubbotChats.count
        revokedSubbotChats = revokedSubbotChats.filter { $0.accountId != accountId }
        let removedRevoked = revokedSubbotChats.count != beforeRevoked
        if removedProfile { persistProfiles() }
        if removedChats { persistBotChats() }
        if removedSubbots { persistSubbotChats() }
        if removedRevoked { persistRevokedSubbotChats() }
        if removedProfile || removedChats || removedSubbots || removedRevoked { revision &+= 1 }
    }

    private func persistProfiles() {
        defaults.set(profilesWithBots.sorted(), forKey: Self.profilesDefaultsKey)
    }

    private func persistBotChats() {
        defaults.set(botChats.map(\.storageKey).sorted(), forKey: Self.botChatsDefaultsKey)
    }

    private func persistSubbotChats() {
        let encoded = subbotChats.map(\.storageKey).sorted()
        defaults.set(encoded, forKey: Self.subbotChatsDefaultsKey)
        if defaults === UserDefaults.standard {
            AppGroup.defaults?.set(encoded, forKey: Self.subbotChatsDefaultsKey)
        }
    }

    private func persistRevokedSubbotChats() {
        defaults.set(revokedSubbotChats.map(\.storageKey).sorted(), forKey: Self.revokedSubbotChatsDefaultsKey)
    }
}
