import Chatmail
import Foundation

/// A command a bot answers to, offered after `/` at the start of the composer.
struct BotCommand: Hashable, Sendable {
    /// Without the slash.
    let name: String
    /// Bot-supplied text, shown as is; empty when the bot gave none.
    let description: String
    /// Optional argument placeholder hint (e.g. `<alias|provider/model>`).
    var args: String? = nil
    /// Optional dynamic argument suggestions (e.g. model aliases for `/model`).
    var options: [String] = []
    /// The bot that offers it, for the row's avatar.
    var bot: MentionRoster.Member? = nil
}

/// A suggested argument value for a slash command (e.g. `gpt` for `/model`).
struct BotCommandOption: Hashable, Sendable {
    let command: BotCommand
    let value: String
}

/// Core has no command list for bots, so the list comes from what is already synced: `/name - description` lines in
/// the bot's status, then `/name` tokens in the bot's messages and in the user's own messages to it.
enum BotCommands {
    private nonisolated static var statusLine: Regex<(Substring, Substring, Substring?)> {
        #/^\s*/([A-Za-z0-9_-]{1,32})(?:@\S+)?(?:(?:\s+[-–—]\s*|\s*:\s*)(.*?))?\s*$/#
    }
    private nonisolated static var token: Regex<(Substring, Substring)> {
        #/(?:^|[^\w/-])/([A-Za-z0-9_-]{1,32})(?![\w/-])/#
    }

    nonisolated static func parse(status: String, bot: MentionRoster.Member? = nil) -> [BotCommand] {
        status.split(whereSeparator: \.isNewline).compactMap { line in
            guard let match = try? statusLine.wholeMatch(in: line) else { return nil }
            return BotCommand(name: String(match.1), description: match.2.map(String.init) ?? "", bot: bot)
        }
    }

    /// Where `/name` is written in `text`, slash included, for links in the history.
    nonisolated static func spans(in text: String) -> [(range: NSRange, command: String)] {
        text.matches(of: token).map { match in
            let range = text.index(before: match.1.startIndex)..<match.1.endIndex
            return (NSRange(range, in: text), String(text[range]))
        }
    }

    /// Commands written in messages, newest first.
    nonisolated static func seen(in messages: [ChatMessage], botIds: Set<Int>) -> [String] {
        var names: [String] = []
        for message in messages.reversed() {
            let fromBot = botIds.contains(message.fromId)
            guard fromBot || (message.isOutgoing && MessageLinks.isBotCommand(message.text)) else { continue }
            // Only the first token of an outgoing message is a command; the rest are its arguments.
            let found = message.text.matches(of: token).map { String($0.1) }
            names += fromBot ? found : Array(found.prefix(1))
        }
        var unique = Set<String>()
        return names.filter { unique.insert($0.lowercased()).inserted }
    }

    /// Structured commands from a live `webxdc-native` `bot-config` v1 snapshot.
    nonisolated static func fromConfig(_ commands: [BotConfigCommand], bot: MentionRoster.Member? = nil) -> [BotCommand] {
        commands.map {
            BotCommand(name: $0.name, description: $0.description, args: $0.args, options: $0.options, bot: bot)
        }
    }

    /// The status list first, then commands only seen in the chat.
    nonisolated static func merge(status: [BotCommand], seen: [String], bot: MentionRoster.Member?) -> [BotCommand] {
        var unique = Set<String>()
        return (status + seen.map { BotCommand(name: $0, description: "", bot: bot) }).filter {
            unique.insert($0.name.lowercased()).inserted
        }
    }

    /// `/`, `/st` with no space yet: the commands whose name starts with what is typed.
    nonisolated static func suggestions(for text: String, in commands: [BotCommand]) -> [BotCommand] {
        guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
        let typed = text.dropFirst().lowercased()
        return commands.filter { $0.name.lowercased().hasPrefix(typed) }
    }

    /// `/model ` or `/model g`: suggests matching `options` for an exact command name after a single space.
    nonisolated static func optionSuggestions(for text: String, in commands: [BotCommand]) -> [BotCommandOption] {
        guard text.hasPrefix("/"), let space = text.firstIndex(of: " ") else { return [] }
        let commandName = text[text.index(after: text.startIndex)..<space]
        guard !commandName.isEmpty, !commandName.contains(where: \.isWhitespace) else { return [] }
        let arg = text[text.index(after: space)...]
        guard !arg.contains(where: \.isWhitespace) else { return [] }
        guard let command = commands.first(where: { $0.name.caseInsensitiveCompare(commandName) == .orderedSame }),
            !command.options.isEmpty
        else { return [] }
        let typed = arg.lowercased()
        if typed.isEmpty {
            return command.options.map { BotCommandOption(command: command, value: $0) }
        }
        let prefixMatches = command.options.filter { $0.lowercased().hasPrefix(typed) }
        let containsMatches = command.options.filter {
            !$0.lowercased().hasPrefix(typed) && $0.lowercased().contains(typed)
        }
        return (prefixMatches + containsMatches).map { BotCommandOption(command: command, value: $0) }
    }
}
