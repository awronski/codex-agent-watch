import Foundation

/// Keep a safe display title available even when the user opts out, so
/// switching protection back on never has to wait for a database read.
struct TaskTitle: Equatable, Sendable {
    let masked: String
    var unmasked: String?
    var text: String { unmasked ?? masked }
}

/// No inference server, network, CLI invocation, or persistent text index.
/// Prefer public outcomes, decisions and questions to the leading list of files.
/// All selected clauses remain in their original order.
enum Summary {
    private static let link = try! NSRegularExpression(pattern: #"\[([^\]\n]+)\]\([^)]+\)"#)
    // Strip paired Markdown emphasis, not recursive path components like **/.
    private static let emphasis = try! NSRegularExpression(
        pattern: #"(?<![\w*/])\*\*(?=[^\s*/])([^\r\n]+?)(?<![\s*/])\*\*(?![\w*/])"#
    )
    private static let paths = try! NSRegularExpression(
        // A /tmp or /root after ** is part of the glob, not an absolute path.
        pattern: #"(?<![\w/*])(?:(?:[.~\w-]+/)+(?:\{([^,{}\s]+),[^{}\n]+\}((?:\.[\w-]+)*)|[\w.-]+\.[a-zA-Z0-9]{1,8}\b(?![*/]))|/root/[\w/*-]+|/(?:Users|private|tmp)/[^\s,;)]+)"#
    )
    private static let pathList = try! NSRegularExpression(
        pattern: #"(?<![\w.])([\w.-]+\.[a-zA-Z0-9]{1,8})…?(?:,\s*[\w.-]+\.[a-zA-Z0-9]{1,8}…?){2,}"#
    )
    private static let fence = try! NSRegularExpression(pattern: "(?s)\u{60}\u{60}\u{60}.*?\u{60}\u{60}\u{60}")
    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let split = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+|[\r\n]+"#)
    private static let important = try! NSRegularExpression(
        pattern: #"\b(?:fail(?:ed|s|ing)?|pass(?:ed|es)?|broken|blocked|fixed|missing|reproduced|replicated|needs?|pause|resume|regression|error|warning|instead|still|conflict|overlap|please|decided|verified|błąd|działa|naprawione|proszę|nie działa|sprawdzone)\b"#,
        options: .caseInsensitive
    )
    private static let evidence = try! NSRegularExpression(
        pattern: #"\b(?:shows?|found|confirmed|because|caused|measured|reduced|faster|slower|root cause|wynik|wykryto|potwierdzone)\b|\d+(?:[.,]\d+)?\s*(?:ms\b|seconds?\b|s\b|%)"#,
        options: .caseInsensitive
    )
    private static let lowContext = try! NSRegularExpression(
        pattern: #"^(?:no (?:other|behavior|planned changes|need to change)|all other edits|if (?:editing|overlap)|please advise conflicts|let me know|will coordinate|parent manages|I (?:ran|can rerun|will run)\b)"#,
        options: .caseInsensitive
    )

    private static func replace(_ pattern: NSRegularExpression, _ text: String, _ replacement: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }

    static func plain(_ text: String) -> String {
        replace(whitespace, text, " ").trimmed
    }

    static func brief(_ original: String, limit: Int = 155) -> String {
        let bounded = String(original.prefix(16_384))
        let noCode = replace(fence, bounded, "\n")
        let clean = replace(emphasis, replace(link, noCode, "$1"), "$1")
            .replacingOccurrences(of: "\u{60}", with: "")
        let compact = plain(clean)
        if compact.isEmpty { return "Code excerpt · Open the original to read it." }
        if compact.count <= limit, compact.filter({ $0 == "/" }).count < 5 { return compact }

        struct Clause {
            let order: Int
            let text: String
            let score: Int
        }
        let lines = replace(split, clean, "\n").split(separator: "\n")
        let clauses = lines.enumerated().compactMap { index, line -> Clause? in
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " #\t-•>"))
            guard trimmed.count >= 4 else { return nil }
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            let matches = paths.matches(in: trimmed, range: range)
            // Keep the filename when it is informative; don't fill the entire
            // preview with build paths. The inspector always has the full text.
            var text = trimmed
            for match in matches.reversed() {
                guard let part = Range(match.range, in: text), !text[part].contains("*") else { continue }
                let short: String
                if let first = Range(match.range(at: 1), in: trimmed),
                   let suffix = Range(match.range(at: 2), in: trimmed) {
                    let name = trimmed[first].split(separator: "/").last ?? trimmed[first]
                    short = String(name) + trimmed[suffix] + "…"
                } else {
                    let token = String(text[part])
                    let name = token.split(separator: "/").last.map(String.init) ?? token
                    short = token.hasPrefix("/root/") ? "@\(name)" : name
                }
                text.replaceSubrange(part, with: short)
            }
            text = plain(replace(pathList, text, "$1…"))
            let question = text.hasSuffix("?")
            let key = important.firstMatch(in: trimmed, range: range) != nil
            let measured = evidence.firstMatch(in: trimmed, range: range) != nil
            let filler = lowContext.firstMatch(in: trimmed, range: range) != nil
            var score = question ? 15 : (measured ? 9 : key ? 7 : 2)
            // Between a raw number and a finding, prefer the explanation.
            if measured && text.count >= 30 && text.count <= limit { score += 1 }
            if index == 0 { score += 5 }
            if filler && !question && !measured { score -= 5 }
            if text.count > limit * 2 { score -= 1 }
            if text.count < 12 && !key && !question { score -= 4 }
            return Clause(order: index, text: text, score: score)
        }.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }

        guard let first = clauses.first else { return compact.clipped(limit) }
        // Reserve space for short questions after a long description of the
        // work. "Any overlap?" by itself isn't a useful account of a post.
        if let second = clauses.dropFirst().first(where: { $0.text != first.text && $0.score > 0 }) {
            let (earlier, later) = first.order < second.order ? (first, second) : (second, first)
            let room = limit - 1 - later.text.count
            // Prefer a single complete outcome to a cut-off claim followed
            // by a second sentence. Keep a closing question with its context.
            if room >= earlier.text.count || (room >= 50 && later.text.hasSuffix("?")) {
                return earlier.text.clipped(room) + " " + later.text
            }
        }
        return first.text.clipped(limit)
    }

    static func title(name: String, fallback: String, redact: Bool = true) -> TaskTitle {
        let source = name.trimmed.nonEmpty ?? fallback.trimmed
        if source.isEmpty || source.hasPrefix("<") || source.hasPrefix("# AGENTS.md") {
            return TaskTitle(masked: "Untitled task")
        }
        // Clipping a token first can leave a prefix too short to recognize.
        let masked = plain(DisplayText.safe(source)).clipped(80)
        return TaskTitle(masked: masked, unmasked: redact ? nil : plain(source).clipped(80))
    }
}

/// Display only explicit public message fields. This also keeps recognizable
/// credentials out of the original-message pane and the copy action.
enum DisplayText {
    // Consume an entire quoted value, including escapes and whitespace. An
    // unterminated quote in a truncated message mustn't expose the remainder.
    // In JSON embedded in a string, a quote preceded by one backslash ends
    // the value; three backslashes escape a quote, four encode a backslash.
    private static let escapedJSONString = #"\\"(?:\\{4}|\\{3}"|\\[^"]|[^\\])*+(?:\\"|\\?\z)"#
    private static let secrets = try! NSRegularExpression(
        pattern: [
            #"-----BEGIN [^\n]*PRIVATE KEY-----[\s\S]*?(?:-----END [^\n]*PRIVATE KEY-----|$)"#,
            #"\b(?:sk-(?:proj-)?[a-z0-9_-]{20,}|gh[pousr]_[a-z0-9_]{20,}|github_pat_[a-z0-9_]{20,}|AKIA[A-Z0-9]{16})\b"#,
            #"\b(?:sk_(?:live|test)_|xox[baprs]-)[a-z0-9_-]{12,}"#,
            #"\bBearer\s+[-\w.~+/=]{8,}"#,
            #"(?<=://)[^:@/?#\s]*:[^/?#\s]*(?=@)"#,
            #"(?:\\?["'])?\b[\w-]*(?:password|secret(?:[_-]?(?:access[_-]?)?key)?|api[_-]?key|access[_-]?token)(?:\\?["'])?\s*[:=]\s*"# +
                #"(?:\#(escapedJSONString)|"(?:\\[\s\S]|[^"\\])*+(?:"|\\?\z)|'(?:\\[\s\S]|[^'\\])*+(?:'|\\?\z)|[^\s,;"']+)"#,
            #"gAAAA[A-Za-z0-9_-]{45,}={0,2}"#
        ].joined(separator: "|"),
        options: .caseInsensitive
    )

    static func safe(_ text: String) -> String {
        secrets.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[redacted]")
    }

    static func publicBody(_ text: String) -> String? {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty, !trimmed.hasPrefix("gAAAA") else { return nil }
        return safe(text)
    }
}
