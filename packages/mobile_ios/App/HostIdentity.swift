import Foundation

// Saved-host labels and duplicate pairings. The catalog is phone-local (labels, selection), so this
// lives beside HostsModel rather than in the core. The Android twin is HostIdentity.kt; keep both in step.

/// The label a host slot gets when nothing better is known (first launch, an unparsable link).
let defaultHostLabel = "My host"

private let pairLinkPrefixes = ["verde://pair?", "https://verdeai.dev/pair?"]

/// The origin a pair link points at. Reads only the query; the `#code=` secret is never touched.
func pairLinkOrigin(_ link: String) -> String? {
    guard let prefix = pairLinkPrefixes.first(where: { link.hasPrefix($0) }) else { return nil }
    let query = link.dropFirst(prefix.count).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    for part in query.split(separator: "&") where part.hasPrefix("host=") {
        let value = String(part.dropFirst(5)).removingPercentEncoding ?? ""
        return value.trimmingCharacters(in: .whitespaces).isEmpty ? nil : value
    }
    return nil
}

private func isIPv4(_ host: String) -> Bool {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { (1...3).contains($0.count) && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
}

/// A short machine name from an origin: `https://richetech.tail1.ts.net:8443` reads "richetech"; IPs stay whole.
func machineLabel(fromOrigin origin: String?) -> String? {
    guard let origin, !origin.isEmpty, let raw = URLComponents(string: origin)?.host else { return nil }
    let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard !host.isEmpty else { return nil }
    if host.contains(":") || isIPv4(host) { return String(host.prefix(128)) }
    let first = host.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? host
    return String((first.isEmpty ? host : first).prefix(128))
}

/// `base`, or "`base` 2", "`base` 3"… so it never matches a label in `taken` (case-insensitive).
func uniqueHostLabel(_ base: String, taken: [String]) -> String {
    let trimmed = String(base.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    let name = trimmed.isEmpty ? defaultHostLabel : trimmed
    let used = Set(taken.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    guard used.contains(name.lowercased()) else { return name }
    var n = 2
    while used.contains("\(name) \(n)".lowercased()) { n += 1 }
    return "\(name) \(n)"
}

/// A new pairing's label: the host's machine name from the link when it has one, never a duplicate.
func defaultPairLabel(link: String?, taken: [String]) -> String {
    uniqueHostLabel(machineLabel(fromOrigin: link.flatMap(pairLinkOrigin)) ?? defaultHostLabel, taken: taken)
}

/// Catalogs saved before labels were unique: later duplicates get a numeric suffix, the first keeps its name.
func disambiguateHostLabels(_ hosts: [SavedHost]) -> [SavedHost] {
    var seen: [String] = []
    let all = hosts.map(\.label)
    return hosts.map { host in
        var host = host
        let trimmed = host.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if seen.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmed }) {
            host.label = uniqueHostLabel(host.label, taken: seen + all)
        }
        seen.append(host.label)
        return host
    }
}

/// True when `label` is `base` with a numeric suffix this file would have added ("My host 2").
private func isSuffixed(_ label: String, base: String) -> Bool {
    let prefix = base + " "
    guard label.lowercased().hasPrefix(prefix.lowercased()) else { return false }
    let rest = label.dropFirst(prefix.count)
    return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isNumber }
}

private func isGenerated(_ label: String, origin: String?) -> Bool {
    let bases = [defaultHostLabel] + (machineLabel(fromOrigin: origin).map { [$0] } ?? [])
    return bases.contains { label.caseInsensitiveCompare($0) == .orderedSame || isSuffixed(label, base: $0) }
}

/// The surviving entry's label after a stale duplicate merges into it. A suffix added only to tell
/// the two apart goes away, and a name the user gave the old entry wins over a generated one.
func mergedHostLabel(keeper: String, keeperOrigin: String?, stale: String, staleOrigin: String?) -> String {
    if isSuffixed(keeper, base: stale) { return stale }
    if isGenerated(keeper, origin: keeperOrigin) && !isGenerated(stale, origin: staleOrigin) { return stale }
    return keeper
}

/// A stale saved host and the live entry for the same runtime that replaces it.
struct StaleHost: Equatable {
    let staleID: String
    let keeperID: String
}

private let mergeableAuth: Set<String> = ["paired", "repair_required"]

private func normalizedOrigin(_ view: HostView) -> String? {
    guard var origin = view.https_url?.trimmingCharacters(in: .whitespaces).lowercased(), !origin.isEmpty else { return nil }
    while origin.hasSuffix("/") { origin.removeLast() }
    return origin.isEmpty ? nil : origin
}

private func isLive(_ row: HostRow) -> Bool {
    guard !row.fatal, let view = row.view else { return false }
    return view.auth_state == "paired" && view.phase == "ready" && view.trust_proposal == nil
}

/// Saved hosts that point at the same runtime as a live, ready entry: same `runtime_id` (the core's
/// pinned identity) or, after a host reinstall, the same HTTPS origin. Re-pairing leaves the old
/// entry behind with dead credentials; it is replaced by the live one. The keeper is the active host
/// when it is live, else the newest live one. A host mid-pairing, mid-removal or awaiting a trust
/// decision is never retired, and two live entries merge only when their runtime ids match.
func staleDuplicateHosts(_ rows: [HostRow], active: String?, pairing: String?) -> [StaleHost] {
    let live = rows.filter(isLive)
    guard !live.isEmpty else { return [] }
    let ordered = live.filter { $0.saved.id == active } + live.filter { $0.saved.id != active }.reversed()
    var out: [StaleHost] = []
    var retired: Set<String> = []
    for keeper in ordered where !retired.contains(keeper.saved.id) {
        guard let keeperView = keeper.view else { continue }
        let runtime = keeperView.runtime_id.flatMap { $0.isEmpty ? nil : $0 }
        let origin = normalizedOrigin(keeperView)
        for row in rows {
            guard let view = row.view else { continue }
            let id = row.saved.id
            if id == keeper.saved.id || retired.contains(id) || id == pairing || row.fatal { continue }
            if !mergeableAuth.contains(view.auth_state) || view.trust_proposal != nil { continue }
            let sameRuntime = runtime != nil && view.runtime_id == runtime
            let sameOrigin = origin != nil && normalizedOrigin(view) == origin
            guard isLive(row) ? sameRuntime : (sameRuntime || sameOrigin) else { continue }
            retired.insert(id)
            out.append(StaleHost(staleID: id, keeperID: keeper.saved.id))
        }
    }
    return out
}
