import Foundation

/// Direct JSONValue → YAML emitter. Used instead of round-tripping through
/// `Yams.dump(object: Any?)` because the latter loses bool/int distinction
/// (`JSONSerialization` produces NSNumber for both) and chokes on certain
/// shapes we get out of the apiserver.
///
/// Output style matches what `kubectl get -o yaml` produces:
///   - 2-space indent
///   - list dashes at the parent key's indent (not nested deeper)
///   - block scalars (`|`) for multi-line strings — essential for ConfigMaps
///     that hold whole `nginx.conf` / shell-script bodies
///   - canonical top-level ordering: apiVersion, kind, metadata, spec, status,
///     then data/stringData/binaryData, then everything else alphabetical
public enum K8sYAMLEmitter {

    public static func emit(_ object: KubernetesObject) -> String {
        var out = ""
        switch object.raw {
        case .object(let dict):
            emitMapping(dict, indent: 0, into: &out)
        case .array(let arr):
            emitSequence(arr, indent: 0, into: &out)
        default:
            out += scalar(object.raw)
            out += "\n"
        }
        return out
    }

    public static func emit(_ value: JSONValue) -> String {
        var out = ""
        switch value {
        case .object(let dict): emitMapping(dict, indent: 0, into: &out)
        case .array(let arr): emitSequence(arr, indent: 0, into: &out)
        default:
            out += scalar(value)
            out += "\n"
        }
        return out
    }

    // MARK: - Mapping

    private static func emitMapping(_ dict: [String: JSONValue], indent: Int, into out: inout String) {
        let pad = String(repeating: "  ", count: indent)
        for key in orderedKeys(of: dict) {
            guard let value = dict[key] else { continue }
            out += pad + escapeKey(key) + ":"
            emitValueAfterKey(value, keyIndent: indent, into: &out)
        }
    }

    /// Emit a value that follows a `key:` token. `keyIndent` is the indent
    /// level at which the key itself sits.
    private static func emitValueAfterKey(_ value: JSONValue, keyIndent: Int, into out: inout String) {
        switch value {
        case .null:
            out += " null\n"
        case .bool(let b):
            out += " " + (b ? "true" : "false") + "\n"
        case .int(let i):
            out += " \(i)\n"
        case .double(let d):
            out += " " + formatDouble(d) + "\n"
        case .string(let s):
            emitStringAfterKey(s, keyIndent: keyIndent, into: &out)
        case .array(let arr):
            if arr.isEmpty {
                out += " []\n"
            } else {
                out += "\n"
                // kubectl style: dashes at the same indent as the parent key.
                emitSequence(arr, indent: keyIndent, into: &out)
            }
        case .object(let dict):
            if dict.isEmpty {
                out += " {}\n"
            } else {
                out += "\n"
                emitMapping(dict, indent: keyIndent + 1, into: &out)
            }
        }
    }

    // MARK: - Sequence

    private static func emitSequence(_ arr: [JSONValue], indent: Int, into out: inout String) {
        let pad = String(repeating: "  ", count: indent)
        for item in arr {
            switch item {
            case .object(let dict):
                emitMappingAsListItem(dict, indent: indent, pad: pad, into: &out)
            case .array(let inner):
                if inner.isEmpty {
                    out += pad + "- []\n"
                } else {
                    out += pad + "-\n"
                    emitSequence(inner, indent: indent + 1, into: &out)
                }
            default:
                out += pad + "- " + inlineScalar(item, baseIndent: indent + 1) + "\n"
            }
        }
    }

    /// Emit an object as a list item: `- firstKey: …` followed by subsequent
    /// keys aligned under the first.
    private static func emitMappingAsListItem(_ dict: [String: JSONValue], indent: Int, pad: String, into out: inout String) {
        let keys = orderedKeys(of: dict)
        guard let firstKey = keys.first else {
            out += pad + "- {}\n"
            return
        }
        let firstValue = dict[firstKey]!
        out += pad + "- " + escapeKey(firstKey) + ":"

        // The first key's value is rendered using the SAME helper as a normal
        // mapping value, but at "keyIndent + 1" — because the first key sits
        // logically one level deeper than the dash.
        emitValueAfterKey(firstValue, keyIndent: indent + 1, into: &out)

        // Subsequent keys: indented to align with the first key (indent + 1).
        let restPad = String(repeating: "  ", count: indent + 1)
        for key in keys.dropFirst() {
            guard let value = dict[key] else { continue }
            out += restPad + escapeKey(key) + ":"
            emitValueAfterKey(value, keyIndent: indent + 1, into: &out)
        }
    }

    // MARK: - String emission

    private static func emitStringAfterKey(_ s: String, keyIndent: Int, into out: inout String) {
        if s.isEmpty {
            out += " \"\"\n"
            return
        }
        if s.contains("\n") {
            // Block scalar. `|-` strips trailing newline; `|` keeps exactly one;
            // `|+` keeps all. We pick the chomp indicator from the source so the
            // round-trip stays faithful.
            let chomp: String
            if s.hasSuffix("\n\n") {
                chomp = "+"
            } else if s.hasSuffix("\n") {
                chomp = ""
            } else {
                chomp = "-"
            }
            out += " |\(chomp)\n"
            let bodyPad = String(repeating: "  ", count: keyIndent + 1)
            // Trim a single trailing newline so we don't double-emit.
            var body = s
            if body.hasSuffix("\n") { body.removeLast() }
            let lines = body.components(separatedBy: "\n")
            for line in lines {
                if line.isEmpty {
                    out += "\n"
                } else {
                    out += bodyPad + line + "\n"
                }
            }
            return
        }
        out += " " + inlineString(s) + "\n"
    }

    private static func inlineScalar(_ value: JSONValue, baseIndent: Int) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return formatDouble(d)
        case .string(let s):
            // Lists of multi-line strings are rare; fall back to a quoted form.
            if s.contains("\n") { return "\"\(escapeContent(s))\"" }
            return inlineString(s)
        case .array: return "[...]"   // shouldn't reach via normal callers
        case .object: return "{...}"  // shouldn't reach via normal callers
        }
    }

    private static func inlineString(_ s: String) -> String {
        needsQuoting(s) ? "\"\(escapeContent(s))\"" : s
    }

    // MARK: - Helpers

    private static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return formatDouble(d)
        case .string(let s): return inlineString(s)
        default: return ""
        }
    }

    private static func formatDouble(_ d: Double) -> String {
        // Avoid "1.0" when the value is an integer-valued double, but keep
        // genuine floats as-is.
        if d.truncatingRemainder(dividingBy: 1) == 0 && abs(d) < 1e15 {
            return String(format: "%.1f", d)  // preserve fractional notation
        }
        return "\(d)"
    }

    private static let preferredKeyOrder: [String] = [
        "apiVersion", "kind", "metadata", "spec", "status",
        "data", "stringData", "binaryData",
        "type", "subsets", "rules", "subjects", "roleRef",
        "name", "namespace", "labels", "annotations",
    ]

    private static func orderedKeys(of dict: [String: JSONValue]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for k in preferredKeyOrder where dict[k] != nil {
            out.append(k); seen.insert(k)
        }
        let rest = dict.keys.filter { !seen.contains($0) }.sorted()
        out.append(contentsOf: rest)
        return out
    }

    private static func escapeKey(_ s: String) -> String {
        // Empty / contains chars that would confuse the parser → quote it.
        if s.isEmpty { return "\"\"" }
        if needsKeyQuoting(s) { return "\"\(escapeContent(s))\"" }
        return s
    }

    private static func needsKeyQuoting(_ s: String) -> Bool {
        // Allow letters, digits, ., -, _, /, :
        for ch in s {
            if ch.isLetter || ch.isNumber { continue }
            if ch == "-" || ch == "_" || ch == "." || ch == "/" || ch == ":" { continue }
            return true
        }
        if let first = s.first, first.isNumber { return true }
        return false
    }

    private static func needsQuoting(_ s: String) -> Bool {
        if s.isEmpty { return true }
        // Anything that starts with a YAML indicator must be quoted.
        let leadingIndicators: Set<Character> = ["!", "&", "*", "-", "?", ":",
                                                 "|", ">", "%", "@", "`",
                                                 "#", ",", "[", "]", "{", "}",
                                                 "\"", "'"]
        if let first = s.first, leadingIndicators.contains(first) { return true }
        // Tokens YAML would interpret as keywords.
        let asKeyword = s.lowercased()
        if ["true", "false", "null", "yes", "no", "~", "on", "off"].contains(asKeyword) {
            return true
        }
        // Looks numeric → must quote to keep it a string.
        if Int(s) != nil { return true }
        if Double(s) != nil { return true }
        // Embedded structure characters.
        if s.contains(": ") || s.contains(" #") { return true }
        // Leading or trailing whitespace.
        if let first = s.first, first.isWhitespace { return true }
        if let last = s.last, last.isWhitespace { return true }
        return false
    }

    private static func escapeContent(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 4)
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if let v = ch.asciiValue, v < 0x20 {
                    out += String(format: "\\x%02x", v)
                } else {
                    out.append(ch)
                }
            }
        }
        return out
    }
}
