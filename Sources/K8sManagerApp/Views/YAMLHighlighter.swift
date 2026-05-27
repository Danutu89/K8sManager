import Foundation
import AppKit

/// A pragmatic YAML highlighter — not a full YAML parser, just enough to make
/// Kubernetes resources readable. Operates line by line so we can re-highlight
/// just the edited line on each keystroke in the live editor.
enum YAMLTokenKind {
    case key, stringValue, number, keyword, comment, dash, punctuation, indicator

    var color: NSColor {
        switch self {
        case .key:         return NSColor(named: "yaml.key") ?? .systemTeal
        case .stringValue: return NSColor(named: "yaml.string") ?? NSColor(red: 0.85, green: 0.55, blue: 0.20, alpha: 1)
        case .number:      return NSColor(named: "yaml.number") ?? .systemOrange
        case .keyword:     return NSColor(named: "yaml.keyword") ?? .systemPurple
        case .comment:     return NSColor(named: "yaml.comment") ?? .secondaryLabelColor
        case .dash:        return NSColor(named: "yaml.dash") ?? .systemPink
        case .punctuation: return .secondaryLabelColor
        case .indicator:   return .systemPurple
        }
    }
}

struct YAMLToken {
    let range: NSRange  // range within the line being tokenised
    let kind: YAMLTokenKind
}

enum YAMLHighlighter {
    /// Apply highlighting to an entire attributed string in-place.
    static func apply(to attr: NSMutableAttributedString) {
        let ns = attr.string as NSString
        // Reset to default colour first so re-highlights are clean.
        attr.addAttribute(.foregroundColor, value: NSColor.labelColor,
                          range: NSRange(location: 0, length: ns.length))
        var pos = 0
        while pos < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: pos, length: 0))
            let line = ns.substring(with: lineRange)
            for tok in tokenize(line: line) {
                let abs = NSRange(
                    location: lineRange.location + tok.range.location,
                    length: tok.range.length)
                attr.addAttribute(.foregroundColor, value: tok.kind.color, range: abs)
            }
            pos = NSMaxRange(lineRange)
        }
    }

    /// Re-highlight just the lines touched by an edit. `editedRange` is in
    /// terms of the post-edit attributed string.
    static func reapply(in attr: NSMutableAttributedString, editedRange: NSRange) {
        let ns = attr.string as NSString
        let safe = NSRange(
            location: min(editedRange.location, ns.length),
            length: min(editedRange.length, max(0, ns.length - editedRange.location)))
        let lineRange = ns.lineRange(for: safe)
        // Reset to default for the affected lines, then re-paint.
        attr.addAttribute(.foregroundColor, value: NSColor.labelColor, range: lineRange)
        var pos = lineRange.location
        while pos < NSMaxRange(lineRange) {
            let r = ns.lineRange(for: NSRange(location: pos, length: 0))
            let line = ns.substring(with: r)
            for tok in tokenize(line: line) {
                let abs = NSRange(
                    location: r.location + tok.range.location,
                    length: tok.range.length)
                attr.addAttribute(.foregroundColor, value: tok.kind.color, range: abs)
            }
            pos = NSMaxRange(r)
        }
    }

    // MARK: - Per-line tokenizer

    static func tokenize(line raw: String) -> [YAMLToken] {
        var tokens: [YAMLToken] = []

        // Locate leading whitespace.
        var cursor = raw.startIndex
        while cursor < raw.endIndex, raw[cursor] == " " || raw[cursor] == "\t" {
            cursor = raw.index(after: cursor)
        }
        let indentCols = raw.distance(from: raw.startIndex, to: cursor)
        let body = raw[cursor...]

        // Blank or whitespace-only.
        if body.isEmpty { return tokens }

        // Comment line.
        if body.first == "#" {
            tokens.append(YAMLToken(
                range: NSRange(location: indentCols, length: body.utf16.count),
                kind: .comment))
            return tokens
        }

        // List marker "- " or bare "-".
        var afterDashIndex = cursor
        var afterDashCols = indentCols
        if body.hasPrefix("- ") || body == "-" {
            tokens.append(YAMLToken(
                range: NSRange(location: indentCols, length: 1),
                kind: .dash))
            // Skip "- "
            afterDashIndex = raw.index(cursor, offsetBy: min(2, body.count))
            afterDashCols = indentCols + (body == "-" ? 1 : 2)
        }

        // Inline comment after a value: drop everything from " #" onwards.
        var endIndex = raw.endIndex
        // Look for " #" not inside a quoted string. Simple heuristic — good enough.
        var inSingle = false
        var inDouble = false
        var scan = afterDashIndex
        while scan < raw.endIndex {
            let ch = raw[scan]
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "#" && !inSingle && !inDouble {
                // Must be preceded by whitespace, or be at the start.
                let prev = scan == afterDashIndex ? Character(" ") : raw[raw.index(before: scan)]
                if prev == " " || prev == "\t" {
                    endIndex = scan
                    let cmtStart = raw.distance(from: raw.startIndex, to: scan)
                    let cmtLen = raw.utf16.count - cmtStart
                    tokens.append(YAMLToken(
                        range: NSRange(location: cmtStart, length: cmtLen),
                        kind: .comment))
                    break
                }
            }
            scan = raw.index(after: scan)
        }

        let payload = raw[afterDashIndex..<endIndex]
        if payload.isEmpty { return tokens }

        // Try to split into key/value at the first ": " (or trailing ":").
        if let colonIdx = findKeyColon(in: payload) {
            let keyPart = payload[payload.startIndex..<colonIdx]
            let keyStart = afterDashCols
            let keyLen = keyPart.utf16.count
            if isLikelyKey(keyPart) {
                tokens.append(YAMLToken(
                    range: NSRange(location: keyStart, length: keyLen),
                    kind: .key))
                // The colon itself.
                let colonCol = keyStart + keyLen
                tokens.append(YAMLToken(
                    range: NSRange(location: colonCol, length: 1),
                    kind: .punctuation))

                // Highlight the value, if any.
                let afterColon = payload.index(after: colonIdx)
                if afterColon < payload.endIndex {
                    let valuePart = payload[afterColon..<payload.endIndex]
                    let valueCol = colonCol + 1
                    appendValueTokens(value: valuePart, baseCol: valueCol, into: &tokens)
                }
                return tokens
            }
        }

        // No key — treat the whole payload as a value.
        appendValueTokens(value: payload, baseCol: afterDashCols, into: &tokens)
        return tokens
    }

    private static func findKeyColon(in s: Substring) -> Substring.Index? {
        // First ": " or trailing ":" — but only if all chars before it look key-like.
        var i = s.startIndex
        var inSingle = false
        var inDouble = false
        while i < s.endIndex {
            let ch = s[i]
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == ":" && !inSingle && !inDouble {
                let next = s.index(after: i)
                if next == s.endIndex { return i }
                if s[next] == " " || s[next] == "\t" { return i }
            }
            i = s.index(after: i)
        }
        return nil
    }

    private static func isLikelyKey(_ s: Substring) -> Bool {
        guard !s.isEmpty else { return false }
        // Strip surrounding quotes.
        var view = s
        if (view.first == "\"" && view.last == "\"") ||
           (view.first == "'" && view.last == "'") {
            view = view.dropFirst().dropLast()
        }
        // K8s keys: letters, digits, `-`, `_`, `.`, `/` (annotations).
        return view.allSatisfy {
            $0.isLetter || $0.isNumber ||
            $0 == "-" || $0 == "_" || $0 == "." || $0 == "/"
        }
    }

    private static func appendValueTokens(
        value: Substring, baseCol: Int, into tokens: inout [YAMLToken]
    ) {
        // Skip leading spaces inside the value region.
        var i = value.startIndex
        var col = baseCol
        while i < value.endIndex, value[i] == " " || value[i] == "\t" {
            i = value.index(after: i)
            col += 1
        }
        let payload = value[i..<value.endIndex]
        if payload.isEmpty { return }

        let trimmed = String(payload).trimmingCharacters(in: .whitespaces)
        let trimmedRangeStart = col
        let trimmedRangeLen = trimmed.utf16.count

        // Block scalar indicators.
        if ["|", ">", "|-", ">-", "|+", ">+"].contains(trimmed) {
            tokens.append(YAMLToken(
                range: NSRange(location: trimmedRangeStart, length: trimmedRangeLen),
                kind: .indicator))
            return
        }

        // Keywords (case-insensitive set used by YAML 1.1; K8s sticks to 1.2 mostly).
        let lower = trimmed.lowercased()
        if ["true", "false", "null", "yes", "no", "~"].contains(lower) {
            tokens.append(YAMLToken(
                range: NSRange(location: trimmedRangeStart, length: trimmedRangeLen),
                kind: .keyword))
            return
        }

        // Numeric.
        if isNumeric(trimmed) {
            tokens.append(YAMLToken(
                range: NSRange(location: trimmedRangeStart, length: trimmedRangeLen),
                kind: .number))
            return
        }

        // Quoted string.
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
           (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            tokens.append(YAMLToken(
                range: NSRange(location: trimmedRangeStart, length: trimmedRangeLen),
                kind: .stringValue))
            return
        }

        // Anchor / alias / tag indicators leading the value.
        if let first = trimmed.first, first == "&" || first == "*" || first == "!" {
            tokens.append(YAMLToken(
                range: NSRange(location: trimmedRangeStart, length: trimmedRangeLen),
                kind: .indicator))
            return
        }

        // Plain unquoted string — leave default colour. (Most K8s values land here.)
    }

    private static func isNumeric(_ s: String) -> Bool {
        if s.isEmpty { return false }
        // Int or double, optionally signed.
        if Int(s) != nil { return true }
        if Double(s) != nil { return true }
        return false
    }
}
