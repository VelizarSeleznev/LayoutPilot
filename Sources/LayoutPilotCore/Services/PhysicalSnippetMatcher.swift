import Foundation

/// Recognizes snippet triggers by the keys pressed while a Russian layout is selected.
///
/// The keys of "@@" type `""` there and those of "@work" type `"цщкл`. Only triggers that start
/// with a symbol take part: keys of a plain word may well spell a Russian one.
///
/// A trigger that shows up as symbols only is ambiguous, because `""` can also be a pair of
/// quotes about to be filled. It expands at once where quotes make no sense (an empty field, an
/// email field), and otherwise only when a space follows: nobody leaves a pair of quotes empty.
struct PhysicalSnippetMatcher {
    struct Match: Equatable {
        /// The trigger as configured.
        var trigger: String
        /// What the keys typed, including the current one unless it is the closing space.
        var typed: String
        /// The space that confirmed the trigger, or empty.
        var boundary: String
    }

    enum Result: Equatable {
        case none
        /// The first key of a possible trigger: a good moment to look at the field.
        case started
        case matched(Match)
    }

    private var typed = ""
    private var keys = ""
    /// A complete trigger that waits for a space.
    private var pending: String?
    /// Whether a trigger may start here: at the beginning of a field or after a space.
    private var atWordStart = true

    /// The caret moved or the field changed.
    mutating func reset(atWordStart: Bool = true) {
        typed = ""
        keys = ""
        pending = nil
        self.atWordStart = atWordStart
    }

    static func isEligible(_ trigger: String) -> Bool {
        guard let first = trigger.first else { return false }
        return !first.isLetter && !first.isNumber && !first.isWhitespace
    }

    /// - Parameters:
    ///   - text: what the key types on the current layout.
    ///   - usText: what the same key types on U.S.
    ///   - triggers: eligible triggers mapped to whether they always wait for a space.
    ///   - quotesAreUnlikely: the field is empty or asks for an email address.
    mutating func handle(
        text: String,
        usText: String?,
        triggers: [String: Bool],
        quotesAreUnlikely: () -> Bool
    ) -> Result {
        defer { atWordStart = text.first?.isWhitespace ?? false }

        if let trigger = pending {
            let match = Match(trigger: trigger, typed: typed, boundary: text)
            clear()
            return text == " " ? .matched(match) : .none
        }
        guard let usText, !usText.isEmpty else {
            clear()
            return .none
        }

        let isStart = keys.isEmpty
        guard !isStart || atWordStart else { return .none }
        let candidate = keys + usText
        if let waitsForSpace = triggers[candidate] {
            typed += text
            let isAmbiguous = !typed.contains(where: \.isLetter)
            if waitsForSpace || (isAmbiguous && !quotesAreUnlikely()) {
                keys = candidate
                pending = candidate
                return isStart ? .started : .none
            }
            let match = Match(trigger: candidate, typed: typed, boundary: "")
            clear()
            return .matched(match)
        }
        guard triggers.keys.contains(where: { $0.hasPrefix(candidate) }) else {
            clear()
            return .none
        }
        keys = candidate
        typed += text
        return isStart ? .started : .none
    }

    private mutating func clear() {
        typed = ""
        keys = ""
        pending = nil
    }
}
