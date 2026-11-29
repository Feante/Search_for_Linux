import Foundation

/// chrome.declarativeNetRequest, the way Chrome matches it
/// (developer.chrome.com/docs/extensions/reference/api/declarativeNetRequest):
/// each extension's rules decide on their own, the highest priority wins
/// and, at one priority, allow beats block beats upgrade beats redirect.
/// Across extensions a block from any of them blocks.
///
/// Built once per change into an index, then asked from CEF's IO thread for
/// every request: rules with requestDomains are found by the request's host,
/// rules with a urlFilter by a token of the filter that has to be in the
/// URL, and only what's left is tried one by one.
final class LinuxDNR {
    enum Outcome: Equatable {
        case proceed
        case block
        case redirect(String)
    }

    struct Request {
        let url: String
        let lowered: String
        let host: String
        let initiatorHost: String?
        let type: String
        let thirdParty: Bool
    }

    final class Rule {
        let id: Int
        let priority: Int
        let action: String
        let redirect: [String: Any]?
        let extensionID: String
        let filter: URLFilter?
        let regex: NSRegularExpression?
        let caseSensitive: Bool
        let requestDomains: [String]?
        let excludedRequestDomains: [String]
        let initiatorDomains: [String]?
        let excludedInitiatorDomains: [String]
        let resourceTypes: Set<String>?
        let excludedResourceTypes: Set<String>
        let domainType: String?

        init?(_ raw: [String: Any], extensionID: String) {
            guard let id = raw["id"] as? Int,
                  let action = raw["action"] as? [String: Any],
                  let type = action["type"] as? String else { return nil }
            let c = raw["condition"] as? [String: Any] ?? [:]
            self.id = id
            self.extensionID = extensionID
            priority = raw["priority"] as? Int ?? 1
            self.action = type
            redirect = action["redirect"] as? [String: Any]
            let sensitive = c["isUrlFilterCaseSensitive"] as? Bool ?? false
            caseSensitive = sensitive
            filter = (c["urlFilter"] as? String).map { URLFilter($0, caseSensitive: sensitive) }
            if let pattern = c["regexFilter"] as? String {
                guard let re = try? NSRegularExpression(pattern: pattern, options: sensitive ? [] : [.caseInsensitive]) else { return nil }
                regex = re
            } else {
                regex = nil
            }
            let lower = { (key: String) in (c[key] as? [String])?.map { $0.lowercased() } }
            requestDomains = lower("requestDomains")
            excludedRequestDomains = lower("excludedRequestDomains") ?? []
            initiatorDomains = lower("initiatorDomains") ?? lower("domains")
            excludedInitiatorDomains = lower("excludedInitiatorDomains") ?? lower("excludedDomains") ?? []
            resourceTypes = (c["resourceTypes"] as? [String]).map(Set.init)
            excludedResourceTypes = Set(c["excludedResourceTypes"] as? [String] ?? [])
            domainType = c["domainType"] as? String
        }

        func matches(_ r: Request) -> Bool {
            if let types = resourceTypes {
                if !types.contains(r.type) { return false }
            } else if r.type == "main_frame" && action != "allowAllRequests" {
                return false  // no resourceTypes: everything but the page itself
            }
            if excludedResourceTypes.contains(r.type) { return false }
            if let domains = requestDomains, !LinuxDNR.within(r.host, domains) { return false }
            if LinuxDNR.within(r.host, excludedRequestDomains) { return false }
            if let domains = initiatorDomains {
                guard let initiator = r.initiatorHost, LinuxDNR.within(initiator, domains) else { return false }
            }
            if let initiator = r.initiatorHost, LinuxDNR.within(initiator, excludedInitiatorDomains) { return false }
            if domainType == "thirdParty" && !r.thirdParty { return false }
            if domainType == "firstParty" && r.thirdParty { return false }
            if let filter, !filter.matches(caseSensitive ? r.url : r.lowered, host: r.host) { return false }
            if let regex {
                let range = NSRange(r.url.startIndex..., in: r.url)
                if regex.firstMatch(in: r.url, range: range) == nil { return false }
            }
            return true
        }

        /// Chrome's order among rules of one priority.
        var rank: Int {
            switch action {
            case "allow": return 5
            case "allowAllRequests": return 4
            case "block": return 3
            case "upgradeScheme": return 2
            case "redirect": return 1
            default: return 0
            }
        }
    }

    /// A urlFilter: `*` anything, `^` a separator or the end, `|` an anchor
    /// at either end, `||` the start of the host or one of its labels.
    struct URLFilter {
        let parts: [String]  // split at *; ^ stays in, matched by hand
        let startAnchor: Bool
        let hostAnchor: Bool
        let endAnchor: Bool
        let token: String?

        init(_ raw: String, caseSensitive: Bool) {
            var text = caseSensitive ? raw : raw.lowercased()
            hostAnchor = text.hasPrefix("||")
            if hostAnchor { text.removeFirst(2) }
            startAnchor = !hostAnchor && text.hasPrefix("|")
            if startAnchor { text.removeFirst() }
            endAnchor = text.hasSuffix("|") && !text.hasSuffix("\\|")
            if endAnchor { text.removeLast() }
            parts = text.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
            token = URLFilter.token(of: text, anchoredStart: hostAnchor || startAnchor, anchoredEnd: endAnchor)
        }

        /// The longest run of letters and digits that is whole in any URL
        /// the filter matches: bounded on both sides by something that
        /// isn't a letter or digit (or an anchor), never by a *.
        static func token(of text: String, anchoredStart: Bool, anchoredEnd: Bool) -> String? {
            let chars = Array(text)
            var best: String?
            var i = 0
            while i < chars.count {
                guard isWord(chars[i]) else { i += 1; continue }
                var j = i
                while j < chars.count, isWord(chars[j]) { j += 1 }
                let before: Character? = i > 0 ? chars[i - 1] : nil
                let after: Character? = j < chars.count ? chars[j] : nil
                let leftOK = before.map { $0 != "*" } ?? anchoredStart
                let rightOK = after.map { $0 != "*" } ?? anchoredEnd
                if leftOK, rightOK, j - i >= 3, j - i > (best?.count ?? 0) {
                    best = String(chars[i..<j])
                }
                i = j
            }
            return best
        }

        static func isWord(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "%") }

        static func isSeparator(_ c: Character) -> Bool {
            !(c.isASCII && (c.isLetter || c.isNumber)) && c != "_" && c != "-" && c != "." && c != "%"
        }

        func matches(_ url: String, host: String) -> Bool {
            let u = Array(url)
            var starts: [Int]
            if hostAnchor {
                // After "scheme://", at the host or after any dot in it.
                guard let schemeEnd = url.range(of: "://") else { return false }
                let hostStart = url.distance(from: url.startIndex, to: schemeEnd.upperBound)
                starts = [hostStart]
                for (k, c) in host.enumerated() where c == "." { starts.append(hostStart + k + 1) }
            } else if startAnchor {
                starts = [0]
            } else {
                starts = Array(0...u.count)
            }
            for s in starts where match(u, from: s, part: 0, anchoredHere: true) { return true }
            return false
        }

        // parts[part] at u[at...] (exactly there when anchoredHere, else
        // anywhere after it), then the rest.
        private func match(_ u: [Character], from at: Int, part: Int, anchoredHere: Bool) -> Bool {
            if part == parts.count { return !endAnchor || at == u.count }
            let p = Array(parts[part])
            let last = part == parts.count - 1
            let positions = anchoredHere ? [at] : Array(at...u.count)
            for s in positions {
                if let end = literal(p, in: u, at: s) {
                    if last {
                        if !endAnchor || end == u.count { return true }
                    } else if match(u, from: end, part: part + 1, anchoredHere: false) {
                        return true
                    }
                }
            }
            return false
        }

        private func literal(_ p: [Character], in u: [Character], at start: Int) -> Int? {
            var i = start
            for (k, c) in p.enumerated() {
                if c == "^" {
                    if i == u.count {
                        // ^ at the very end matches the end of the URL,
                        // and only if nothing else follows in the pattern.
                        return k == p.count - 1 ? i : nil
                    }
                    guard URLFilter.isSeparator(u[i]) else { return nil }
                    i += 1
                } else {
                    guard i < u.count, u[i] == c else { return nil }
                    i += 1
                }
            }
            return i
        }
    }

    /// One extension's rules, indexed.
    final class Index {
        let extensionID: String
        var byDomain: [String: [Rule]] = [:]
        var byToken: [String: [Rule]] = [:]
        var rest: [Rule] = []
        let count: Int

        init(extensionID: String, rules: [Rule]) {
            self.extensionID = extensionID
            count = rules.count
            for rule in rules {
                if let domains = rule.requestDomains, !domains.isEmpty {
                    for d in domains { byDomain[d, default: []].append(rule) }
                } else if let token = rule.filter?.token {
                    byToken[token, default: []].append(rule)
                } else {
                    rest.append(rule)
                }
            }
        }

        func best(for r: Request, tokens: Set<Substring>) -> Rule? {
            var best: Rule?
            func consider(_ rule: Rule) {
                guard rule.matches(r) else { return }
                if let b = best, (b.priority, b.rank) >= (rule.priority, rule.rank) { return }
                best = rule
            }
            var label = Substring(r.host)
            while true {
                byDomain[String(label)]?.forEach(consider)
                guard let dot = label.firstIndex(of: ".") else { break }
                label = label[label.index(after: dot)...]
            }
            for t in tokens { byToken[String(t)]?.forEach(consider) }
            rest.forEach(consider)
            return best
        }
    }

    private let lock = NSLock()
    private var indexes: [Index] = []
    /// Per browser: extensions whose allowAllRequests matched its page.
    private var allowedPages: [Int: Set<String>] = [:]

    func replace(_ new: [Index]) {
        lock.lock()
        indexes = new
        lock.unlock()
    }

    var ruleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return indexes.reduce(0) { $0 + $1.count }
    }

    /// Called from CEF's IO thread.
    func decide(browser: Int, url: String, initiator: String?, type: String) -> Outcome {
        guard url.hasPrefix("http") || url.hasPrefix("ws") else { return .proceed }
        if let initiator, initiator.hasPrefix("search-extension://") { return .proceed }
        lock.lock()
        let current = indexes
        var pageAllowed = allowedPages[browser] ?? []
        lock.unlock()
        if current.isEmpty { return .proceed }

        let lowered = url.lowercased()
        let host = URLComponents(string: url)?.host?.lowercased() ?? ""
        let initiatorHost = initiator.flatMap { URLComponents(string: $0)?.host?.lowercased() }
        let third = initiatorHost.map { LinuxDNR.site($0) != LinuxDNR.site(host) } ?? false
        let r = Request(url: url, lowered: lowered, host: host, initiatorHost: type == "main_frame" ? nil : initiatorHost,
                        type: type, thirdParty: type == "main_frame" ? false : third)
        let tokens: Set<Substring> = Set(lowered.split(whereSeparator: { !URLFilter.isWord($0) }).filter { $0.count >= 3 })

        if type == "main_frame" { pageAllowed = [] }
        var outcome = Outcome.proceed
        for index in current where !pageAllowed.contains(index.extensionID) {
            guard let rule = index.best(for: r, tokens: tokens) else { continue }
            switch rule.action {
            case "allowAllRequests":
                if type == "main_frame" || type == "sub_frame" { pageAllowed.insert(index.extensionID) }
            case "allow":
                continue
            case "block":
                outcome = .block
            case "upgradeScheme":
                if case .proceed = outcome, url.hasPrefix("http://") {
                    outcome = .redirect("https://" + url.dropFirst("http://".count))
                }
            case "redirect":
                if case .proceed = outcome, let to = redirectTarget(rule, url: url) { outcome = .redirect(to) }
            default:
                break
            }
            if outcome == .block { break }
        }
        if type == "main_frame" {
            lock.lock()
            allowedPages[browser] = pageAllowed
            lock.unlock()
        }
        return outcome
    }

    private func redirectTarget(_ rule: Rule, url: String) -> String? {
        guard let r = rule.redirect else { return nil }
        if let to = r["url"] as? String { return to }
        if let path = r["extensionPath"] as? String { return "search-extension://\(rule.extensionID)\(path.hasPrefix("/") ? "" : "/")\(path)" }
        if let sub = r["regexSubstitution"] as? String, let re = rule.regex {
            let range = NSRange(url.startIndex..., in: url)
            guard let m = re.firstMatch(in: url, range: range) else { return nil }
            // Chrome writes groups as \1; NSRegularExpression as $1.
            let template = sub.replacingOccurrences(of: #"\\(\d)"#, with: "\\$$1", options: .regularExpression)
            return re.replacementString(for: m, in: url, offset: 0, template: template)
        }
        return nil
    }

    /// host is domain, or under it.
    static func within(_ host: String, _ domains: [String]) -> Bool {
        domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The site a host belongs to, for first and third party: its last two
    /// labels, three under a two-letter country's second level (co.uk).
    static func site(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let last2 = labels.suffix(2)
        if last2.last!.count == 2, ["co", "com", "net", "org", "ac", "gov", "edu", "ne", "or"].contains(String(last2.first!)) {
            return labels.suffix(3).joined(separator: ".")
        }
        return last2.joined(separator: ".")
    }

    /// CEF's cef_resource_type_t as declarativeNetRequest names it.
    static func typeName(_ cef: Int32) -> String {
        switch cef {
        case 0, 19: return "main_frame"
        case 1, 20: return "sub_frame"
        case 2: return "stylesheet"
        case 3: return "script"
        case 4, 12: return "image"
        case 5: return "font"
        case 7, 17: return "object"
        case 8: return "media"
        case 13: return "xmlhttprequest"
        case 14: return "ping"
        case 16: return "csp_report"
        default: return "other"
        }
    }
}
