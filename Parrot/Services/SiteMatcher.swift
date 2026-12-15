import Foundation

/// Pure rules for "Websites to ignore" (#169): which host a browser URL is
/// on, whether it is on the list, and what a typed entry becomes. Host only:
/// no paths, no ports. Covered by the logic harness.
enum SiteMatcher {

    /// The host of an http(s) URL: lowercased, trailing dot stripped,
    /// punycode. Nil for anything else (chrome://, about:blank, file:,
    /// data:, blob:), an IPv6 literal, or no host at all.
    static func host(ofURL url: String) -> String? {
        let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sep = text.range(of: "://") else { return nil }
        let scheme = text[..<sep.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        return hostPart(String(text[sep.upperBound...]))
    }

    /// Whether a browser URL's host is on the list. False when the URL has
    /// no host.
    static func matches(url: String, patterns: Set<String>) -> Bool {
        guard let host = host(ofURL: url) else { return false }
        return matches(host: host, patterns: patterns)
    }

    /// Exact host, or a subdomain of an entry: "chatgpt.com" covers
    /// "www.chatgpt.com" but not "notchatgpt.com". IP addresses only ever
    /// match exactly.
    static func matches(host: String, patterns: Set<String>) -> Bool {
        let h = normalizedHost(host)
        guard !h.isEmpty else { return false }
        if isIPv4(h) { return patterns.contains(h) }
        return patterns.contains { p in
            h == p || (!isIPv4(p) && h.hasSuffix("." + p))
        }
    }

    /// What a typed or pasted entry is stored as, or nil when it can't be a
    /// site. Drops the scheme, path, query, port, user name, a leading
    /// "www." or "*.", and a trailing dot. Needs a dot, so "com" alone is
    /// refused rather than ignoring every .com site.
    static func normalizedEntry(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) {
            text.removeSubrange(scheme)
        }
        guard let raw = hostPart(text) else { return nil }
        var host = raw
        for prefix in ["*.", ".", "www."] where host.hasPrefix(prefix) {
            host = String(host.dropFirst(prefix.count))
        }
        guard host.contains("."),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }),
              host.unicodeScalars.allSatisfy({ allowedHostChars.contains($0) })
        else { return nil }
        return host
    }

    /// Dotted-quad IPv4 ("192.168.1.10").
    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber)
                && (Int(part) ?? 256) <= 255
        }
    }

    // MARK: Helpers

    private static let allowedHostChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")

    /// "user@Host.COM:8080/path?q#f" → "host.com". Nil for an IPv6 literal
    /// or an empty host.
    private static func hostPart(_ afterScheme: String) -> String? {
        var authority = afterScheme
        if let end = authority.firstIndex(where: { "/?#".contains($0) }) {
            authority = String(authority[..<end])
        }
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        guard !authority.hasPrefix("[") else { return nil }
        if let colon = authority.firstIndex(of: ":") {
            authority = String(authority[..<colon])
        }
        let host = normalizedHost(authority)
        return host.isEmpty ? nil : host
    }

    /// Lowercased, trailing dot stripped, non-ASCII labels as punycode.
    static func normalizedHost(_ host: String) -> String {
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h.split(separator: ".", omittingEmptySubsequences: false)
            .map { label in
                label.allSatisfy(\.isASCII) ? String(label) : (punycode(String(label)).map { "xn--" + $0 } ?? String(label))
            }
            .joined(separator: ".")
    }

    /// RFC 3492 Punycode encoding of one label (without the "xn--" prefix).
    static func punycode(_ label: String) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        let input = label.unicodeScalars.map { Int($0.value) }
        var output = input.filter { $0 < 0x80 }.map { Character(UnicodeScalar(UInt8($0))) }
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append("-") }
        func digit(_ d: Int) -> Character {
            Character(UnicodeScalar(UInt8(d < 26 ? d + 97 : d + 22)))
        }
        func adapt(_ delta: Int, _ numPoints: Int, _ first: Bool) -> Int {
            var delta = first ? delta / damp : delta / 2
            delta += delta / numPoints
            var k = 0
            while delta > ((base - tMin) * tMax) / 2 {
                delta /= base - tMin
                k += base
            }
            return k + (base - tMin + 1) * delta / (delta + skew)
        }
        var n = 0x80, delta = 0, bias = 72
        while handled < input.count {
            guard let m = input.filter({ $0 >= n }).min() else { return nil }
            delta += (m - n) * (handled + 1)
            n = m
            for c in input {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, handled + 1, handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            n += 1
        }
        return String(output)
    }
}
