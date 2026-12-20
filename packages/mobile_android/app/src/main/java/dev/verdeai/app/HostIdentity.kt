package dev.verdeai.app

import dev.verdeai.core.HostView
import java.net.URI
import java.net.URLDecoder

/*
 * Saved-host labels and duplicate pairings. The catalog is phone-local (labels, selection), so this
 * lives beside HostsModel rather than in the core. The iOS twin is HostIdentity.swift; keep both in step.
 */

/** The label a host slot gets when nothing better is known (first launch, an unparsable link). */
internal const val DEFAULT_HOST_LABEL = "My host"

private val PAIR_LINK_PREFIXES = listOf("verde://pair?", "https://verdeai.dev/pair?")
private val IPV4 = Regex("""\d{1,3}(\.\d{1,3}){3}""")

/** The origin a pair link points at. Reads only the query; the `#code=` secret is never touched. */
internal fun pairLinkOrigin(link: String): String? {
    val query = PAIR_LINK_PREFIXES.firstOrNull { link.startsWith(it) }?.let { link.substring(it.length) } ?: return null
    val host = query.substringBefore('#').split('&').firstOrNull { it.startsWith("host=") }?.substring(5) ?: return null
    return try { URLDecoder.decode(host, "UTF-8").takeIf { it.isNotBlank() } } catch (_: Exception) { null }
}

/** A short machine name from an origin: `https://richetech.tail1.ts.net:8443` reads "richetech"; IPs stay whole. */
internal fun machineLabelFromOrigin(origin: String?): String? {
    if (origin.isNullOrBlank()) return null
    val host = try { URI(origin).host } catch (_: Exception) { null }?.trim('[', ']')?.takeIf { it.isNotBlank() } ?: return null
    if (host.contains(':') || IPV4.matches(host)) return host.take(128)
    return host.substringBefore('.').ifBlank { host }.take(128)
}

/** [base], or "[base] 2", "[base] 3"… so it never matches a label in [taken] (case-insensitive). */
internal fun uniqueHostLabel(base: String, taken: Collection<String>): String {
    val name = base.trim().take(120).ifEmpty { DEFAULT_HOST_LABEL }
    val used = taken.mapTo(mutableSetOf()) { it.trim().lowercase() }
    if (name.lowercase() !in used) return name
    var n = 2
    while ("$name $n".lowercase() in used) n++
    return "$name $n"
}

/** A new pairing's label: the host's machine name from the link when it has one, never a duplicate. */
internal fun defaultPairLabel(link: String?, taken: Collection<String>): String =
    uniqueHostLabel(machineLabelFromOrigin(link?.let(::pairLinkOrigin)) ?: DEFAULT_HOST_LABEL, taken)

/** Catalogs saved before labels were unique: later duplicates get a numeric suffix, first one keeps its name. */
internal fun disambiguateHostLabels(hosts: List<SavedHost>): List<SavedHost> {
    val seen = mutableListOf<String>()
    return hosts.map { host ->
        val label = if (seen.any { it.equals(host.label.trim(), ignoreCase = true) }) uniqueHostLabel(host.label, seen + hosts.map { it.label }) else host.label
        seen += label
        if (label == host.label) host else host.copy(label = label)
    }
}

/** True when [label] is [base] with a numeric suffix this file would have added ("My host 2"). */
private fun isSuffixed(label: String, base: String): Boolean {
    if (!label.startsWith("$base ", ignoreCase = true)) return false
    val rest = label.substring(base.length + 1)
    return rest.isNotEmpty() && rest.all { it.isDigit() }
}

private fun isGenerated(label: String, origin: String?): Boolean {
    val bases = listOfNotNull(DEFAULT_HOST_LABEL, machineLabelFromOrigin(origin))
    return bases.any { label.equals(it, ignoreCase = true) || isSuffixed(label, it) }
}

/**
 * The surviving entry's label after a stale duplicate merges into it. A suffix added only to tell
 * the two apart goes away, and a name the user gave the old entry wins over a generated one.
 */
internal fun mergedHostLabel(keeperLabel: String, keeperOrigin: String?, staleLabel: String, staleOrigin: String?): String = when {
    isSuffixed(keeperLabel, staleLabel) -> staleLabel
    isGenerated(keeperLabel, keeperOrigin) && !isGenerated(staleLabel, staleOrigin) -> staleLabel
    else -> keeperLabel
}

/** A stale saved host and the live entry for the same runtime that replaces it. */
internal data class StaleHost(val staleId: String, val keeperId: String)

private val MERGEABLE_AUTH = setOf("paired", "repair_required")

private fun normalizedOrigin(view: HostView): String? = view.https_url?.trim()?.trimEnd('/')?.lowercase()?.takeIf { it.isNotEmpty() }

private fun HostRow.live() = !fatal && view != null && view.auth_state == "paired" && view.phase == "ready" && view.trust_proposal == null

/**
 * Saved hosts that point at the same runtime as a live, ready entry: same `runtime_id` (the core's
 * pinned identity) or, after a host reinstall, the same HTTPS origin. Re-pairing leaves the old
 * entry behind with dead credentials; it is replaced by the live one. The keeper is the active host
 * when it is live, else the newest live one. A host mid-pairing, mid-removal or awaiting a trust
 * decision is never retired, and two live entries merge only when their runtime ids match.
 */
internal fun staleDuplicateHosts(rows: List<HostRow>, active: String?, pairing: String?): List<StaleHost> {
    val live = rows.filter { it.live() }
    if (live.isEmpty()) return emptyList()
    val ordered = live.filter { it.saved.id == active } + live.filter { it.saved.id != active }.reversed()
    val out = mutableListOf<StaleHost>()
    val retired = mutableSetOf<String>()
    for (keeper in ordered) {
        if (keeper.saved.id in retired) continue
        val keeperView = keeper.view!!
        val runtime = keeperView.runtime_id?.takeIf { it.isNotBlank() }
        val origin = normalizedOrigin(keeperView)
        for (row in rows) {
            val view = row.view ?: continue
            val id = row.saved.id
            if (id == keeper.saved.id || id in retired || id == pairing || row.fatal) continue
            if (view.auth_state !in MERGEABLE_AUTH || view.trust_proposal != null) continue
            val sameRuntime = runtime != null && view.runtime_id == runtime
            val sameOrigin = origin != null && normalizedOrigin(view) == origin
            val match = if (row.live()) sameRuntime else sameRuntime || sameOrigin
            if (!match) continue
            retired += id
            out += StaleHost(id, keeper.saved.id)
        }
    }
    return out
}
