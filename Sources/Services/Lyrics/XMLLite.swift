import Foundation

/// A tiny XML reader that keeps every text node exactly as written —
/// whitespace between `<span>`s is meaningful in TTML lyrics — and works the
/// same on Apple platforms and Linux (no `XMLParser` / FoundationXML).
enum XMLLite {

    final class Element {
        let name: String
        let attributes: [String: String]
        var children: [Node] = []
        weak var parent: Element?

        init(name: String, attributes: [String: String]) {
            self.name = name
            self.attributes = attributes
        }

        /// Local name without the namespace prefix (`ttm:agent` → `agent`).
        var localName: String { name.split(separator: ":").last.map(String.init) ?? name }

        /// Attribute by local name, ignoring the prefix (`ttm:role`, `role`).
        func attribute(_ local: String) -> String? {
            if let v = attributes[local] { return v }
            for (k, v) in attributes where k.split(separator: ":").last.map(String.init) == local { return v }
            return nil
        }

        var elements: [Element] {
            children.compactMap { if case .element(let e) = $0 { return e } else { return nil } }
        }

        /// All text inside, in document order.
        var textContent: String {
            children.map { node -> String in
                switch node {
                case .text(let t): return t
                case .element(let e): return e.textContent
                }
            }.joined()
        }

        func descendants(_ local: String) -> [Element] {
            var out: [Element] = []
            for e in elements {
                if e.localName == local { out.append(e) }
                out += e.descendants(local)
            }
            return out
        }

        func first(_ local: String) -> Element? {
            for e in elements {
                if e.localName == local { return e }
                if let found = e.first(local) { return found }
            }
            return nil
        }
    }

    enum Node {
        case element(Element)
        case text(String)
    }

    /// Parses `xml` into a document root. Returns `nil` for input without
    /// any element. Malformed nesting is tolerated (unmatched close tags are
    /// ignored, open elements are closed at the end).
    static func parse(_ xml: String) -> Element? {
        let chars = Array(xml.unicodeScalars)
        var i = 0
        let root = Element(name: "#document", attributes: [:])
        var stack: [Element] = [root]
        var text = String.UnicodeScalarView()

        func flushText() {
            guard !text.isEmpty else { return }
            stack.last!.children.append(.text(unescape(String(text))))
            text = String.UnicodeScalarView()
        }

        func starts(with s: String, at index: Int) -> Bool {
            var k = index
            for u in s.unicodeScalars {
                guard k < chars.count, chars[k] == u else { return false }
                k += 1
            }
            return true
        }

        func find(_ s: String, from index: Int) -> Int? {
            var k = index
            while k < chars.count {
                if starts(with: s, at: k) { return k }
                k += 1
            }
            return nil
        }

        while i < chars.count {
            let c = chars[i]
            guard c == "<" else {
                text.append(c)
                i += 1
                continue
            }
            if starts(with: "<!--", at: i) {
                flushText()
                i = (find("-->", from: i + 4) ?? chars.count - 3) + 3
                continue
            }
            if starts(with: "<![CDATA[", at: i) {
                let end = find("]]>", from: i + 9) ?? chars.count
                stack.last!.children.append(.text(String(String.UnicodeScalarView(chars[(i + 9)..<min(end, chars.count)]))))
                i = end + 3
                continue
            }
            if starts(with: "<?", at: i) || starts(with: "<!", at: i) {
                flushText()
                i = (find(">", from: i) ?? chars.count - 1) + 1
                continue
            }
            // A tag.
            flushText()
            var k = i + 1
            var quote: Unicode.Scalar?
            while k < chars.count {
                let ch = chars[k]
                if let q = quote {
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == ">" {
                    break
                }
                k += 1
            }
            let inner = String(String.UnicodeScalarView(chars[(i + 1)..<min(k, chars.count)]))
            i = k + 1
            if inner.hasPrefix("/") {
                let name = inner.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                if let index = stack.lastIndex(where: { $0.name == name }), index > 0 {
                    stack.removeSubrange(index...)
                }
                continue
            }
            let selfClosing = inner.hasSuffix("/")
            let body = selfClosing ? String(inner.dropLast()) : inner
            let (name, attributes) = parseTag(body)
            guard !name.isEmpty else { continue }
            let element = Element(name: name, attributes: attributes)
            element.parent = stack.last
            stack.last!.children.append(.element(element))
            if !selfClosing { stack.append(element) }
        }
        flushText()
        return root.elements.isEmpty ? nil : root
    }

    private static func parseTag(_ body: String) -> (String, [String: String]) {
        let scalars = Array(body.unicodeScalars)
        var i = 0
        func skipSpace() { while i < scalars.count, CharacterSet.whitespacesAndNewlines.contains(scalars[i]) { i += 1 } }
        func readName() -> String {
            var s = String.UnicodeScalarView()
            while i < scalars.count, !CharacterSet.whitespacesAndNewlines.contains(scalars[i]), scalars[i] != "=", scalars[i] != "/" {
                s.append(scalars[i]); i += 1
            }
            return String(s)
        }
        skipSpace()
        let name = readName()
        var attributes: [String: String] = [:]
        while i < scalars.count {
            skipSpace()
            let key = readName()
            if key.isEmpty { i += 1; continue }
            skipSpace()
            guard i < scalars.count, scalars[i] == "=" else { attributes[key] = ""; continue }
            i += 1
            skipSpace()
            guard i < scalars.count else { break }
            var value = String.UnicodeScalarView()
            if scalars[i] == "\"" || scalars[i] == "'" {
                let q = scalars[i]
                i += 1
                while i < scalars.count, scalars[i] != q { value.append(scalars[i]); i += 1 }
                i += 1
            } else {
                while i < scalars.count, !CharacterSet.whitespacesAndNewlines.contains(scalars[i]) { value.append(scalars[i]); i += 1 }
            }
            attributes[key] = unescape(String(value))
        }
        return (name, attributes)
    }

    /// Decodes the five XML entities and numeric character references.
    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let entity = s[s.index(after: i)..<semi]
                var replacement: String?
                switch entity {
                case "lt": replacement = "<"
                case "gt": replacement = ">"
                case "amp": replacement = "&"
                case "quot": replacement = "\""
                case "apos": replacement = "'"
                default:
                    if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                        if let v = UInt32(entity.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { replacement = String(Character(u)) }
                    } else if entity.hasPrefix("#") {
                        if let v = UInt32(entity.dropFirst()), let u = Unicode.Scalar(v) { replacement = String(Character(u)) }
                    }
                }
                if let replacement {
                    out += replacement
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}
