import Foundation

public enum TranscriptParser {
    public static func extractTranscript(from output: String) -> String {
        if let jsonText = textFromJSON(output) {
            return jsonText
        }

        let usefulLines = output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { !isLogLine($0) }

        guard let lastLine = usefulLines.last else {
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return stripTimestampPrefix(from: lastLine)
    }

    private static func textFromJSON(_ output: String) -> String? {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String
        else {
            return nil
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isLogLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.hasPrefix("loading ")
            || lower.hasPrefix("loaded ")
            || lower.hasPrefix("transcribing ")
            || lower.hasPrefix("download")
            || lower.hasPrefix("model ")
            || lower.hasPrefix("warning:")
            || lower.hasPrefix("error:")
    }

    private static func stripTimestampPrefix(from line: String) -> String {
        guard line.hasPrefix("["),
              let closeBracket = line.firstIndex(of: "]")
        else {
            return line
        }

        let afterBracket = line.index(after: closeBracket)
        return String(line[afterBracket...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
