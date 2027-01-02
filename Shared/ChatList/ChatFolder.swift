import Chatmail
import SwiftUI

/// Folder tag colors: 23 curated swatches ordered by perceptual hue (warm -> cool -> neutral),
/// plus an arbitrary 24-bit sRGB `.custom(UInt32)` picked by the user.
enum ChatFolderColor: Hashable, Sendable, Identifiable {
    // Row 1 — warm to green (0° -> 162°)
    case red
    case coral
    case orange
    case amber
    case yellow
    case lime
    case green
    case mint
    // Row 2 — cool spectrum (178° -> 282°)
    case teal
    case cyan
    case sky
    case blue
    case cobalt
    case indigo
    case violet
    case purple
    // Row 3 — magenta/rose (300° -> 352°) + neutrals
    case orchid
    case magenta
    case pink
    case rose
    case brown
    case slate
    case graphite
    // Arbitrary 24-bit sRGB color (0xRRGGBB).
    case custom(UInt32)

    /// Curated presets in colorimetric order for the 3-row folder color grid.
    nonisolated static let presets: [ChatFolderColor] = [
        .red, .coral, .orange, .amber, .yellow, .lime, .green, .mint,
        .teal, .cyan, .sky, .blue, .cobalt, .indigo, .violet, .purple,
        .orchid, .magenta, .pink, .rose, .brown, .slate, .graphite,
    ]

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    nonisolated var storageKey: String {
        switch self {
        case .red: "red"
        case .coral: "coral"
        case .orange: "orange"
        case .amber: "amber"
        case .yellow: "yellow"
        case .lime: "lime"
        case .green: "green"
        case .mint: "mint"
        case .teal: "teal"
        case .cyan: "cyan"
        case .sky: "sky"
        case .blue: "blue"
        case .cobalt: "cobalt"
        case .indigo: "indigo"
        case .violet: "violet"
        case .purple: "purple"
        case .orchid: "orchid"
        case .magenta: "magenta"
        case .pink: "pink"
        case .rose: "rose"
        case .brown: "brown"
        case .slate: "slate"
        case .graphite: "graphite"
        case .custom(let hex): String(format: "#%06X", hex & 0xFFFFFF)
        }
    }

    var id: String { storageKey }

    nonisolated init?(storageKey: String) {
        switch storageKey {
        case "red": self = .red
        case "coral": self = .coral
        case "orange": self = .orange
        case "amber": self = .amber
        case "yellow": self = .yellow
        case "lime": self = .lime
        case "green": self = .green
        case "mint": self = .mint
        case "teal": self = .teal
        case "cyan": self = .cyan
        case "sky": self = .sky
        case "blue": self = .blue
        case "cobalt": self = .cobalt
        case "indigo": self = .indigo
        case "violet": self = .violet
        case "purple": self = .purple
        case "orchid": self = .orchid
        case "magenta": self = .magenta
        case "pink": self = .pink
        case "rose": self = .rose
        case "brown": self = .brown
        case "slate": self = .slate
        case "graphite": self = .graphite
        default:
            guard storageKey.hasPrefix("#") else { return nil }
            let digits = storageKey.dropFirst()
            guard digits.count == 6,
                digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                let value = UInt32(digits, radix: 16)
            else {
                return nil
            }
            self = .custom(value & 0xFFFFFF)
        }
    }

    /// Raw 24-bit sRGB value when this color is `.custom`, preserving what the user picked.
    nonisolated var customRGBHex: UInt32? {
        if case .custom(let hex) = self { return hex & 0xFFFFFF }
        return nil
    }

    /// Contrast-safe 24-bit sRGB value used for rendering dots, swatches, and tag foregrounds.
    nonisolated func resolvedHex(isDark: Bool) -> UInt32 {
        switch self {
        case .red: isDark ? 0xFF5147 : 0xFF3B30
        case .coral: isDark ? 0xFF7152 : 0xF25C3B
        case .orange: isDark ? 0xFF9F0A : 0xFF9500
        case .amber: isDark ? 0xF5B41A : 0xE59A00
        case .yellow: isDark ? 0xFFD60A : 0xD9B500
        case .lime: isDark ? 0x9BE028 : 0x7CB518
        case .green: isDark ? 0x46D160 : 0x34C759
        case .mint: isDark ? 0x34D399 : 0x10B981
        case .teal: isDark ? 0x2DD4BF : 0x0D9488
        case .cyan: isDark ? 0x40C4DC : 0x30B0C7
        case .sky: isDark ? 0x38BDF8 : 0x0EA5E9
        case .blue: isDark ? 0x3D9AF5 : 0x007AFF
        case .cobalt: isDark ? 0x5B8DF7 : 0x2563EB
        case .indigo: isDark ? 0x7A78F0 : 0x5856D6
        case .violet: isDark ? 0x9F6BFF : 0x7C3AED
        case .purple: isDark ? 0xBF66EE : 0xAF52DE
        case .orchid: isDark ? 0xDF5AF0 : 0xC026D3
        case .magenta: isDark ? 0xF24CB0 : 0xD61F8C
        case .pink: isDark ? 0xFF4D80 : 0xE6397A
        case .rose: isDark ? 0xDC2F55 : 0xC81E45
        case .brown: isDark ? 0xC48A5E : 0xA2683C
        case .slate: isDark ? 0x94A3B8 : 0x64748B
        case .graphite: isDark ? 0x98989D : 0x6E6E73
        case .custom(let hex):
            NewDesignThemeCatalog.ensureMinimumContrast(
                hex & 0xFFFFFF,
                against: [isDark ? 0x1C1C1E : 0xFFFFFF],
                minRatio: 3.5,
                isDark: isDark
            )
        }
    }

    /// Primary color used for the dot, swatch, and tag foreground.
    func color(isDark: Bool) -> Color {
        Color(hex: resolvedHex(isDark: isDark))
    }

    func tagBackground(isDark: Bool) -> Color {
        color(isDark: isDark).opacity(isDark ? 0.18 : 0.12)
    }

    var accessibilityName: String {
        switch self {
        case .red: String(localized: "Red")
        case .coral: String(localized: "Coral")
        case .orange: String(localized: "Orange")
        case .amber: String(localized: "Amber")
        case .yellow: String(localized: "Yellow")
        case .lime: String(localized: "Lime")
        case .green: String(localized: "Green")
        case .mint: String(localized: "Mint")
        case .teal: String(localized: "Teal")
        case .cyan: String(localized: "Cyan")
        case .sky: String(localized: "Sky")
        case .blue: String(localized: "Blue")
        case .cobalt: String(localized: "Cobalt")
        case .indigo: String(localized: "Indigo")
        case .violet: String(localized: "Violet")
        case .purple: String(localized: "Purple")
        case .orchid: String(localized: "Orchid")
        case .magenta: String(localized: "Magenta")
        case .pink: String(localized: "Pink")
        case .rose: String(localized: "Rose")
        case .brown: String(localized: "Brown")
        case .slate: String(localized: "Slate")
        case .graphite: String(localized: "Graphite")
        case .custom: String(localized: "Custom Color")
        }
    }
}

extension ChatFolderColor: Codable {
    nonisolated static func == (lhs: ChatFolderColor, rhs: ChatFolderColor) -> Bool {
        lhs.storageKey == rhs.storageKey
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(storageKey)
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let color = ChatFolderColor(storageKey: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid folder color: \(raw)")
        }
        self = color
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageKey)
    }
}

/// Chat types that can be included in a folder.
enum ChatFolderIncludeCategory: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case contacts
    case nonContacts
    case groups
    case channels
    case unmuted
    case muted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .contacts: String(localized: "Contacts")
        case .nonContacts: String(localized: "Non-Contacts")
        case .groups: String(localized: "Groups")
        case .channels: String(localized: "Channels")
        case .unmuted: String(localized: "Unmuted")
        case .muted: String(localized: "Muted")
        }
    }

    var systemImage: String {
        switch self {
        case .contacts: "person.fill"
        case .nonContacts: "person.badge.plus"
        case .groups: "person.2.fill"
        case .channels: "megaphone.fill"
        case .unmuted: "bell.fill"
        case .muted: "bell.slash.fill"
        }
    }

    var badgeHex: UInt32 {
        switch self {
        case .contacts: 0x0A84FF
        case .nonContacts: 0xFF9F0A
        case .groups: 0x34C759
        case .channels: 0xFF453A
        case .unmuted: 0x00C7BE
        case .muted: 0x8E8E93
        }
    }

    nonisolated func matches(_ item: ChatListItem) -> Bool {
        switch self {
        case .contacts:
            item.chatType == "Single" && !item.isContactRequest && !item.isSelfTalk && !item.isDeviceTalk
        case .nonContacts:
            item.isContactRequest
        case .groups:
            item.chatType == "Group"
        case .channels:
            item.chatType == "InBroadcast" || item.chatType == "OutBroadcast"
        case .unmuted:
            !item.isMuted
        case .muted:
            item.isMuted
        }
    }
}

/// Chat states that can be excluded from a folder.
enum ChatFolderExcludeCategory: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case muted
    case read
    case archived

    var id: String { rawValue }

    var title: String {
        switch self {
        case .muted: String(localized: "Muted")
        case .read: String(localized: "Read")
        case .archived: String(localized: "Archived")
        }
    }

    var systemImage: String {
        switch self {
        case .muted: "bell.slash.fill"
        case .read: "checkmark.message.fill"
        case .archived: "archivebox.fill"
        }
    }

    var badgeHex: UInt32 {
        switch self {
        case .muted: 0x8E8E93
        case .read: 0x0A84FF
        case .archived: 0x8E8E93
        }
    }

    nonisolated func matches(_ item: ChatListItem) -> Bool {
        switch self {
        case .muted: item.isMuted
        case .read: item.freshMessageCounter == 0
        case .archived: item.isArchived
        }
    }
}

/// Stable cross-device key for matching a chat across devices when synced via iCloud Drive.
extension ChatListItem {
    nonisolated var folderSyncKey: String {
        if isSelfTalk { return "self" }
        if isDeviceTalk { return "device" }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(chatType.lowercased()):\(normalized)"
    }
}

/// One user-configured chat folder.
struct ChatFolder: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var title: String
    var color: ChatFolderColor?
    var includeCategories: Set<ChatFolderIncludeCategory>
    var excludeCategories: Set<ChatFolderExcludeCategory>
    var includedChatIds: [Int]
    var excludedChatIds: [Int]
    var includedChatKeys: [String]
    var excludedChatKeys: [String]
    /// When true, chats matching this folder are hidden from the All Chats tab.
    var hideFromAllChats: Bool
    /// Non-nil when created from a recommended preset, so it hides from Recommended Folders.
    var presetKey: String?

    init(
        id: UUID = UUID(),
        title: String,
        color: ChatFolderColor? = nil,
        includeCategories: Set<ChatFolderIncludeCategory> = [],
        excludeCategories: Set<ChatFolderExcludeCategory> = [],
        includedChatIds: [Int] = [],
        excludedChatIds: [Int] = [],
        includedChatKeys: [String] = [],
        excludedChatKeys: [String] = [],
        hideFromAllChats: Bool = false,
        presetKey: String? = nil
    ) {
        self.id = id
        self.title = title
        self.color = color
        self.includeCategories = includeCategories
        self.excludeCategories = excludeCategories
        self.includedChatIds = includedChatIds
        self.excludedChatIds = excludedChatIds
        self.includedChatKeys = includedChatKeys
        self.excludedChatKeys = excludedChatKeys
        self.hideFromAllChats = hideFromAllChats
        self.presetKey = presetKey
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        // Unknown future color keys from a newer device fall back to nil instead of breaking iCloud folder sync.
        color = (try? container.decodeIfPresent(ChatFolderColor.self, forKey: .color)) ?? nil
        includeCategories = try container.decode(Set<ChatFolderIncludeCategory>.self, forKey: .includeCategories)
        excludeCategories = try container.decode(Set<ChatFolderExcludeCategory>.self, forKey: .excludeCategories)
        includedChatIds = try container.decode([Int].self, forKey: .includedChatIds)
        excludedChatIds = try container.decode([Int].self, forKey: .excludedChatIds)
        includedChatKeys = try container.decode([String].self, forKey: .includedChatKeys)
        excludedChatKeys = try container.decode([String].self, forKey: .excludedChatKeys)
        hideFromAllChats = (try? container.decodeIfPresent(Bool.self, forKey: .hideFromAllChats)) ?? false
        presetKey = try container.decodeIfPresent(String.self, forKey: .presetKey)
    }

    var isValid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!includeCategories.isEmpty || !includedChatIds.isEmpty || !includedChatKeys.isEmpty)
    }

    nonisolated func matches(_ item: ChatListItem) -> Bool {
        // Runs for every row and folder on each refresh, and most folders have no keys to compare with.
        lazy var key = item.folderSyncKey
        if excludedChatIds.contains(item.id) || (!excludedChatKeys.isEmpty && excludedChatKeys.contains(key)) {
            return false
        }
        if includedChatIds.contains(item.id) || (!includedChatKeys.isEmpty && includedChatKeys.contains(key)) {
            return true
        }
        if excludeCategories.contains(where: { $0.matches(item) }) {
            return false
        }
        return includeCategories.contains(where: { $0.matches(item) })
    }

    mutating func include(_ item: ChatListItem) {
        let key = item.folderSyncKey
        excludedChatIds.removeAll { $0 == item.id }
        excludedChatKeys.removeAll { $0 == key }
        if !includedChatIds.contains(item.id) { includedChatIds.append(item.id) }
        if !includedChatKeys.contains(key) { includedChatKeys.append(key) }
    }

    mutating func exclude(_ item: ChatListItem) {
        let key = item.folderSyncKey
        let wasIncludedExplicitly = includedChatIds.contains(item.id) || includedChatKeys.contains(key)
        includedChatIds.removeAll { $0 == item.id }
        includedChatKeys.removeAll { $0 == key }
        // If it would still match via a category, explicitly exclude it.
        if !wasIncludedExplicitly || matches(item) {
            if !excludedChatIds.contains(item.id) { excludedChatIds.append(item.id) }
            if !excludedChatKeys.contains(key) { excludedChatKeys.append(key) }
        }
    }
}

/// Identifies a tab in the chat list folder bar (All Chats or a custom folder).
enum ChatFolderTabId: Hashable, Codable, Sendable, Identifiable {
    case allChats
    case folder(UUID)

    var id: String {
        switch self {
        case .allChats: "all"
        case .folder(let uuid): uuid.uuidString
        }
    }
}

/// Predefined recommended folders shown in Settings -> Chat Folders.
enum RecommendedChatFolder: String, CaseIterable, Identifiable, Sendable {
    case unread
    case personal
    case unmuted
    case muted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .unread: String(localized: "Unread")
        case .personal: String(localized: "Personal")
        case .unmuted: String(localized: "Unmuted")
        case .muted: String(localized: "Muted")
        }
    }

    var subtitle: String {
        switch self {
        case .unread: String(localized: "New messages from all chats.")
        case .personal: String(localized: "Only messages from personal chats.")
        case .unmuted: String(localized: "Only messages from unmuted chats.")
        case .muted: String(localized: "Only messages from muted chats.")
        }
    }

    func makeFolder() -> ChatFolder {
        switch self {
        case .unread:
            ChatFolder(
                title: title,
                includeCategories: [.contacts, .nonContacts, .groups, .channels],
                excludeCategories: [.read, .archived],
                presetKey: rawValue
            )
        case .personal:
            ChatFolder(
                title: title,
                includeCategories: [.contacts, .nonContacts],
                excludeCategories: [],
                presetKey: rawValue
            )
        case .unmuted:
            ChatFolder(
                title: title,
                includeCategories: [.unmuted],
                excludeCategories: [.archived],
                presetKey: rawValue
            )
        case .muted:
            ChatFolder(
                title: title,
                includeCategories: [.muted],
                excludeCategories: [.archived],
                presetKey: rawValue
            )
        }
    }
}

/// Serializable snapshot stored locally and optionally synced via iCloud Drive.
struct ChatFolderSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 2
    var version: Int = currentVersion
    var updatedAt: Date
    var folders: [ChatFolder]
    var tabOrder: [ChatFolderTabId]
    var showFolderTags: Bool

    static let empty = ChatFolderSnapshot(
        updatedAt: .distantPast,
        folders: [],
        tabOrder: [.allChats],
        showFolderTags: false
    )

    /// Returns a copy without device-local chat IDs, leaving only cross-device sync keys for iCloud transfer.
    nonisolated func strippingLocalChatIds() -> ChatFolderSnapshot {
        var copy = self
        copy.folders = folders.map { folder in
            var stripped = folder
            stripped.includedChatIds = []
            stripped.excludedChatIds = []
            return stripped
        }
        return copy
    }
}
