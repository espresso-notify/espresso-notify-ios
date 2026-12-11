// Which notification links the SDK may open.
//
// The rules are those of the React Native SDK (`_parseAllowList`, `_deepLinkVerdict`)
// and the Android `DeepLinkPolicy`, so one allow-list means the same thing on
// the three platforms:
//
//   - An allow-list entry is a scheme (`"myapp://"` or `"myapp:"`), which allows every link of
//     that scheme, or a scheme and host (`"https://shop.example.com"`, `"myapp://offers"`, a host
//     and an optional port, no path, no wildcard), which allows that host only. `"https://"`
//     alone allows every HTTPS link; name a host instead. An entry of another shape is ignored.
//   - Whatever the list says, a link is never opened when its scheme is `javascript`, `data`,
//     `file`, `vbscript`, `blob`, `about`, `intent` or `content`, when it is longer than 2048
//     characters, has a space or a control character, has no scheme, or is an `http(s)` link with
//     no host or with credentials (`user@host`).
//   - A link that matches no entry is not opened. The default list is empty.

import Foundation

enum DeepLinkVerdict: Sendable, Equatable {
    case ok
    /// Never opened, whatever the allow-list says.
    case refused
    /// Well formed, but its scheme or host is not in the allow-list.
    case notAllowed
}

struct DeepLinkPolicy: Sendable {

    static let maxLength = 2048
    static let refusedSchemes: Set<String> = ["javascript", "data", "file", "vbscript", "blob", "about", "intent", "content"]

    private enum Entry: Sendable, Equatable {
        case scheme(String)
        case host(scheme: String, authority: String)
    }

    private let entries: [Entry]

    init(allowList: [String]) {
        var parsed: [Entry] = []
        for raw in allowList {
            if let scheme = Self.firstGroup(#"^([A-Za-z][A-Za-z0-9+.-]*):(?://)?$"#, in: raw) {
                parsed.append(.scheme(scheme.lowercased()))
            } else if let (scheme, authority) = Self.twoGroups(#"^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#@\s]+)$"#, in: raw) {
                parsed.append(.host(scheme: scheme.lowercased(), authority: authority.lowercased()))
            }
        }
        entries = parsed
    }

    func verdict(for url: String) -> DeepLinkVerdict {
        if url.count > Self.maxLength || url.unicodeScalars.contains(where: Self.isSpaceOrControl) { return .refused }
        guard let scheme = Self.firstGroup(#"^([A-Za-z][A-Za-z0-9+.-]*):"#, in: url)?.lowercased() else { return .refused }
        if Self.refusedSchemes.contains(scheme) { return .refused }
        let authority = Self.firstGroup(#"^[A-Za-z][A-Za-z0-9+.-]*://([^/?#]*)"#, in: url)
        if scheme == "https" || scheme == "http" {
            guard let authority, !authority.isEmpty, !authority.contains("@") else { return .refused }
        }
        for entry in entries {
            switch entry {
            case .scheme(let allowed) where allowed == scheme:
                return .ok
            case .host(let allowedScheme, let allowedAuthority)
                where allowedScheme == scheme && authority?.lowercased() == allowedAuthority:
                return .ok
            default:
                continue
            }
        }
        return .notAllowed
    }

    // MARK: - parsing helpers

    private static func isSpaceOrControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        groups(pattern, in: text)?.first
    }

    private static func twoGroups(_ pattern: String, in text: String) -> (String, String)? {
        guard let g = groups(pattern, in: text), g.count == 2 else { return nil }
        return (g[0], g[1])
    }

    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}
