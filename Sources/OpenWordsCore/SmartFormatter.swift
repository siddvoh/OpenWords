import Foundation

public struct FormattedTranscript: Equatable, Sendable {
    public let text: String
    public let shouldPressEnter: Bool
}

public enum SmartFormatter {
    public static func format(_ input: String) -> String {
        formatWithActions(input).text
    }

    public static func formatWithActions(_ input: String) -> FormattedTranscript {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return FormattedTranscript(text: text, shouldPressEnter: false)
        }

        let shouldPressEnter = consumesTrailingPressEnter(&text)
        text = replaceSpokenFormatting(in: text)
        text = removePunctuationBeforeFillers(in: text)
        text = removeFillers(in: text)
        text = normalizeSpacing(in: text)
        return FormattedTranscript(text: capitalizeSentenceStarts(text), shouldPressEnter: shouldPressEnter)
    }

    private static func consumesTrailingPressEnter(_ text: inout String) -> Bool {
        let pattern = #"(?:[,.;:!?]\s*)?\b(?:press|hit|send)\s+(?:enter|return)\s*$"#
        guard text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else {
            return false
        }

        text = text.replacingOccurrences(
            of: pattern,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        return true
    }

    private static func replaceSpokenFormatting(in input: String) -> String {
        var text = input
        let replacements: [(String, String)] = [
            (#"\bnew paragraph\b"#, "\n\n"),
            (#"\bnew line\b"#, "\n"),
            (#"\bfull stop\b"#, "."),
            (#"\bperiod\b"#, "."),
            (#"\bexclamation (mark|point)\b"#, "!"),
            (#"\bquestion mark\b"#, "?"),
            (#"\bcomma\b"#, ","),
            (#"\bcolon\b"#, ":"),
            (#"\bsemicolon\b"#, ";")
        ]

        for (pattern, replacement) in replacements {
            text = text.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }

        return text
    }

    private static func removePunctuationBeforeFillers(in input: String) -> String {
        input.replacingOccurrences(
            of: #"[\.\!\?]\s+(um+|uh+|erm|er|ah+|hmm+)\b[,]?"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func removeFillers(in input: String) -> String {
        input.replacingOccurrences(
            of: #"\b(um+|uh+|erm|er|ah+|hmm+)\b[,]?"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func normalizeSpacing(in input: String) -> String {
        var text = input
        text = text.replacingOccurrences(of: #"[ \t]+([\.,!\?:;])"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"([\.,!\?:;])(?=\S)"#, with: "$1 ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[ \t]*\n[ \t]*"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capitalizeSentenceStarts(_ input: String) -> String {
        var result = ""
        var shouldCapitalize = true

        for character in input {
            if shouldCapitalize, character.isLetter {
                result.append(String(character).uppercased())
                shouldCapitalize = false
                continue
            }

            result.append(character)

            if ".!?\n".contains(character) {
                shouldCapitalize = true
            } else if !character.isWhitespace {
                shouldCapitalize = false
            }
        }

        return result
    }
}

public struct TextReplacement: Equatable, Sendable {
    public let source: String
    public let target: String

    public init(source: String, target: String) {
        self.source = source
        self.target = target
    }
}

public enum TextReplacements {
    public static func parse(_ input: String) -> [TextReplacement] {
        input
            .split(whereSeparator: \.isNewline)
            .compactMap { rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else {
                    return nil
                }

                let separator = line.firstIndex(of: "\t") ?? line.firstIndex(of: "=")
                guard let separator else {
                    return nil
                }

                let source = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
                let target = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !source.isEmpty else {
                    return nil
                }

                return TextReplacement(source: String(source), target: String(target))
            }
    }

    public static func apply(_ replacements: [TextReplacement], to input: String) -> String {
        replacements
            .sorted { $0.source.count > $1.source.count }
            .reduce(input) { partial, replacement in
                let escaped = NSRegularExpression.escapedPattern(for: replacement.source)
                let pattern = #"(?i)(?<![\p{L}\p{N}])"# + escaped + #"(?![\p{L}\p{N}])"#
                return partial.replacingOccurrences(
                    of: pattern,
                    with: replacement.target,
                    options: .regularExpression
                )
            }
    }
}
