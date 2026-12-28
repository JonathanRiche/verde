import AVFoundation
import CryptoKit
import SwiftUI
import UIKit

/*
 * Image and video previews under a settled chat message, for the files its text cites (Android
 * parity). Bytes come only from the authenticated `/api/file` route the file viewer uses, on a host
 * that is already connected; small decoded thumbnails stay in a bounded memory cache and nothing is
 * written to disk. The inline link never changes, so a preview that can't load simply disappears.
 * Videos attached to a message are read by attachment id instead (`/api/attachment/video`); until one
 * loads, and on hosts that don't serve them, the message keeps its file chip.
 */

// MARK: - Rules (pure)

enum MediaKind { case image, video
    static func of(_ path: String) -> MediaKind? {
        switch ViewerKind.of(path) {
        case .image: return .image
        case .video: return .video
        default: return nil
        }
    }
}

enum MediaLimits {
    static let perMessage = 12
    static let perHost = 2
    static let cacheBytes = 24 * 1024 * 1024
    static let missLifetime: TimeInterval = 60
    static let posterTimeout: Duration = .seconds(30)
    static func image(metered: Bool) -> UInt32 { (metered ? 4 : 16) * 1024 * 1024 }
    /// Ranged bytes a poster may read before the tile stays plain.
    static func poster(metered: Bool) -> Int64 { (metered ? 1 : 4) * 1024 * 1024 }
}

/// Image and video files cited in rendered blocks: distinct paths in reading order, never from
/// fenced code (it carries no citations), at most `limit`.
func mediaCitations(_ blocks: [MdBlock], limit: Int = MediaLimits.perMessage) -> [FileCitation] {
    var seen: Set<String> = []
    var out: [FileCitation] = []
    func scan(_ text: AttributedString) {
        for run in text.runs {
            guard out.count < limit, let url = run[AttributeScopes.FoundationAttributes.LinkAttribute.self],
                  let cited = citation(from: url), MediaKind.of(cited.path) != nil,
                  seen.insert(cited.path).inserted else { continue }
            out.append(cited)
        }
    }
    func visit(_ blocks: [MdBlock]) {
        for block in blocks where out.count < limit {
            switch block {
            case .paragraph(let text), .heading(_, let text): scan(text)
            case .bullets(_, let items): items.forEach(visit)
            case .quote(let inner): visit(inner)
            case .table(let rows): rows.forEach { $0.forEach(scan) }
            case .code, .rule: break
            }
        }
    }
    visit(blocks)
    return out
}

/// The host copy a preview shows and opens. A path shared by several hosts means the chat's own
/// host; without a copy there, nothing is guessed.
struct MediaTarget: Equatable {
    let hostID: String
    let workspaceID: String
    let hostLabel: String?
}

func mediaTarget(_ citation: FileCitation, originHostID: String?, originWorkspaceID: String, slices: [DeviceSlice]) -> MediaTarget? {
    switch resolveFileCitation(citation, originHostID: originHostID, originWorkspaceID: originWorkspaceID, slices: slices) {
    case .direct(let hostID, let workspaceID, let label):
        return hostID.map { MediaTarget(hostID: $0, workspaceID: workspaceID, hostLabel: label) }
    case .ambiguous(_, let candidates):
        return candidates.first { $0.hostID == originHostID }.map { MediaTarget(hostID: $0.hostID, workspaceID: $0.workspaceID, hostLabel: nil) }
    }
}

/// Media box: always 160 tall, `160 * aspect` wide within 96–240.
func mediaBoxSize(_ pixels: CGSize?) -> CGSize {
    guard let pixels, pixels.width > 0, pixels.height > 0 else { return CGSize(width: 160, height: 160) }
    return CGSize(width: min(240, max(96, (160 * pixels.width / pixels.height).rounded())), height: 160)
}

/// "m:ss", or "h:mm:ss" from an hour; nil for unknown or live durations.
func mediaDurationLabel(_ seconds: Double?) -> String? {
    guard let seconds, seconds.isFinite, seconds > 0, seconds < 360_000 else { return nil }
    let total = Int(seconds)
    return total < 3600 ? String(format: "%d:%02d", total / 60, total % 60)
        : String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
}

/// Includes the message text, so a file overwritten later shows fresh in the newer message.
func mediaCacheKey(hostID: String?, workspaceID: String, path: String, text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    return [hostID ?? "", workspaceID, digest, path].joined(separator: "|")
}

// MARK: - Attached videos

private let attachmentPrefix = "verde-attachment:"
private let playableExtensions: Set<String> = ["mp4", "m4v", "mov"]

private func isAttachmentID(_ id: Substring) -> Bool {
    id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

/// `verde-attachment:<workspace>/<thread>/<id>/<file name>`: the `file_open` path of an attached
/// video. The core turns it into the host's attachment route by id; it is never a file path, and the
/// name only serves the viewer (kind, title, shared copy).
func isAttachedVideoPath(_ path: String) -> Bool {
    guard path.hasPrefix(attachmentPrefix) else { return false }
    let parts = path.dropFirst(attachmentPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 4, parts.allSatisfy({ !$0.isEmpty }) else { return false }
    return isAttachmentID(parts[parts.count - 2])
}

/// The extension of an attachment both apps can play, from its type, or from its name when the
/// type says nothing. Nil for every other attachment.
func attachedVideoExtension(_ attachment: ChatAttachment) -> String? {
    switch attachment.mime.lowercased() {
    case "video/mp4": return "mp4"
    case "video/x-m4v": return "m4v"
    case "video/quicktime": return "mov"
    case "application/octet-stream":
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        return playableExtensions.contains(ext) ? ext : nil
    default: return nil
    }
}

/// Where to read a user's attached video, or nil when the row keeps its chip: not sent yet, not a
/// playable video, or not kept by the host under an id.
func attachedVideoPath(_ attachment: ChatAttachment, row: ChatRow, workspaceID: String, threadID: String) -> String? {
    guard row.role == "user", row.delivery == "committed",
          let reference = attachment.reference, reference.hasPrefix(attachmentPrefix) else { return nil }
    return attachedVideoPath(attachment, id: String(reference.dropFirst(attachmentPrefix.count)), workspaceID: workspaceID, threadID: threadID)
}

/// The same for an attachment the host keeps under `id`, such as a companion's shared file.
func attachedVideoPath(_ attachment: ChatAttachment, id: String, workspaceID: String, threadID: String) -> String? {
    guard attachedVideoExtension(attachment) != nil, isAttachmentID(id[...]), !workspaceID.isEmpty, !workspaceID.contains("/"), !threadID.isEmpty else { return nil }
    return attachmentPrefix + workspaceID + "/" + threadID + "/" + id + "/" + attachedVideoName(attachment)
}

/// The name the chip shows as one path component, always with a video extension.
func attachedVideoName(_ attachment: ChatAttachment) -> String {
    let name = fileAttachmentDisplayName(name: attachment.name, mime: attachment.mime).replacingOccurrences(of: "/", with: "_")
    guard !playableExtensions.contains((name as NSString).pathExtension.lowercased()), let ext = attachedVideoExtension(attachment) else { return name }
    return name + "." + ext
}

// MARK: - Cache

struct MediaThumbnail {
    /// Nil for a video that exists but whose poster couldn't be read.
    var image: UIImage?
    var duration: Double?
    /// Pixels held in memory, for the cache bound.
    var cost: Int { image?.cgImage.map { $0.bytesPerRow * $0.height } ?? 0 }
}

enum MediaOutcome {
    case ready(MediaThumbnail)
    /// Over the metered limit: the tile offers to load it.
    case tapToLoad
    /// Not previewable; remembered briefly.
    case missing
    /// Offline, busy or interrupted: hidden now, tried again when shown next.
    case unavailable
}

/// What a failed fetch means for a preview (`files.zig` codes).
func mediaFailure(_ code: String?, metered: Bool) -> MediaOutcome {
    switch code {
    case "too_large": return metered ? .tapToLoad : .missing
    case "not_found", "forbidden", "unsupported", "invalid_path", "host_file_too_large": return .missing
    default: return .unavailable
    }
}

/// Least-recently-used thumbnails bounded by decoded bytes, plus short-lived misses.
struct MediaCache {
    private struct Entry { let host: String; let value: MediaThumbnail; let cost: Int; var used: UInt64 }
    private var entries: [String: Entry] = [:]
    private var misses: [String: (host: String, at: Date)] = [:]
    private var clock: UInt64 = 0
    private(set) var bytes = 0
    let limit: Int
    init(limit: Int = MediaLimits.cacheBytes) { self.limit = limit }

    mutating func value(_ key: String) -> MediaThumbnail? {
        guard var entry = entries[key] else { return nil }
        clock += 1; entry.used = clock; entries[key] = entry
        return entry.value
    }
    mutating func put(_ key: String, host: String, _ value: MediaThumbnail, cost: Int? = nil) {
        // Entries without a poster still count, so they can't pile up without bound.
        let cost = max(1024, cost ?? value.cost)
        remove(key)
        guard cost <= limit else { return }
        clock += 1
        entries[key] = Entry(host: host, value: value, cost: cost, used: clock)
        bytes += cost
        while bytes > limit, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key { remove(oldest) }
    }
    mutating func miss(_ key: String, host: String, now: Date = Date()) {
        misses = misses.filter { now.timeIntervalSince($0.value.at) < MediaLimits.missLifetime }
        misses[key] = (host, now)
    }
    func missed(_ key: String, now: Date = Date()) -> Bool {
        misses[key].map { now.timeIntervalSince($0.at) < MediaLimits.missLifetime } ?? false
    }
    mutating func clear(host: String) {
        for key in entries.filter({ $0.value.host == host }).map(\.key) { remove(key) }
        misses = misses.filter { $0.value.host != host }
    }
    private mutating func remove(_ key: String) {
        if let old = entries.removeValue(forKey: key) { bytes -= old.cost }
    }
}

// MARK: - Loader

@MainActor final class MediaPreviewStore {
    static let shared = MediaPreviewStore()
    private var cache = MediaCache()
    private var active: [String: Int] = [:]

    func cached(_ key: String) -> MediaThumbnail? { cache.value(key) }
    /// Puts a finished preview in place without reading it from a host (screenshots).
    func keep(_ key: String, host: String, _ value: MediaThumbnail) { cache.put(key, host: host, value) }
    func missed(_ key: String) -> Bool { cache.missed(key) }
    /// Signing out or forgetting a host drops what was fetched from it.
    func clear(host: String) { cache.clear(host: host) }

    /// `path` is absolute, or an attached video's `file_open` path. `full` is the user's tap on a tile over the metered limit.
    func load(key: String, hostID: String, host: CoreHost, path: String, kind: MediaKind, metered: Bool, full: Bool, maxPixel: CGFloat) async -> MediaOutcome {
        if let value = cache.value(key) { return .ready(value) }
        if cache.missed(key) { return .missing }
        do {
            while active[hostID, default: 0] >= MediaLimits.perHost { try await Task.sleep(for: .milliseconds(100)) }
            active[hostID, default: 0] += 1
            defer { active[hostID, default: 1] -= 1 }
            // Another tile for the same file may have finished while this one waited.
            if let value = cache.value(key) { return .ready(value) }
            let value: MediaThumbnail
            switch kind {
            case .image:
                let file = try await host.fetchFile(path: path, kind: .file, limit: MediaLimits.image(metered: metered && !full))
                let decoded = await Task.detached(priority: .utility) { downsampledImage(data: file.data, maxPixel: maxPixel) }.value
                guard let decoded else { cache.miss(key, host: hostID); return .missing }
                value = MediaThumbnail(image: decoded)
            case .video:
                value = try await poster(host: host, path: path, budget: MediaLimits.poster(metered: metered), maxPixel: maxPixel)
            }
            try Task.checkCancellation()
            cache.put(key, host: hostID, value)
            return .ready(value)
        } catch let failure as FileFetchFailure {
            // An older host without ranges: the video exists, but reading a poster would pull all of it.
            // An attached video keeps its chip instead.
            if kind == .video, failure.code == "too_large", !isAttachedVideoPath(path) {
                cache.put(key, host: hostID, MediaThumbnail())
                return .ready(MediaThumbnail())
            }
            let outcome = mediaFailure(failure.code, metered: metered && !full && kind == .image)
            if case .missing = outcome { cache.miss(key, host: hostID) }
            return outcome
        } catch { return .unavailable }
    }

    /// First frame and duration through bounded ranged reads; the video itself is never downloaded.
    /// Throws only when the file can't be reached at all.
    private func poster(host: CoreHost, path: String, budget: Int64, maxPixel: CGFloat) async throws -> MediaThumbnail {
        let file = try await host.fetchFile(path: path, kind: .audio, limit: ViewerKind.video.limit)
        guard let ranges = file.audio else { return MediaThumbnail() }
        ranges.limitReads(budget)
        // Closing fails AVFoundation's pending reads, which ends the loads below.
        let deadline = Task {
            try? await Task.sleep(for: MediaLimits.posterTimeout)
            if !Task.isCancelled { ranges.close() }
        }
        defer { deadline.cancel() }
        let value = await withTaskCancellationHandler {
            var value = MediaThumbnail()
            let asset = ranges.asset
            if let duration = try? await asset.load(.duration) { value.duration = duration.seconds }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            if let frame = try? await generator.image(at: .zero) { value.image = UIImage(cgImage: frame.image) }
            return value
        } onCancel: { ranges.close() }
        // The asset only holds its loader weakly.
        withExtendedLifetime(file) {}
        return value
    }
}

// MARK: - Views

private struct OpenViewerKey: EnvironmentKey { static let defaultValue: ((ViewerRequest) -> Void)? = nil }
extension EnvironmentValues {
    /// Opens a file on a host that is already chosen (previews), without asking which device.
    var openViewer: ((ViewerRequest) -> Void)? {
        get { self[OpenViewerKey.self] }
        set { self[OpenViewerKey.self] = newValue }
    }
}

/// One horizontally scrolling row of previews; it takes no space once nothing can be shown.
struct MediaPreviewStrip: View {
    let citations: [FileCitation]
    let text: String
    let model: TranscriptModel
    /// Paths hidden after a retryable failure; forgotten when a host connects or the row returns.
    @State private var hidden: Set<String> = []
    @ScaledMetric(relativeTo: .body) private var label: CGFloat = 18

    var body: some View {
        let browse = model.browse
        // Reconnecting retries previews; nothing here ever opens a connection.
        let hosts = browse.hosts.rows.map { "\($0.saved.id):\($0.view?.phase ?? "")" }.joined(separator: ",")
        let tiles = citations.map { cited in
            (cited, mediaCacheKey(hostID: browse.hostID, workspaceID: model.workspaceID, path: cited.path, text: text))
        }.filter { !hidden.contains($0.0.path) && !MediaPreviewStore.shared.missed($0.1) }
        VStack(spacing: 0) {
            if !tiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 6) {
                        ForEach(tiles, id: \.1) { cited, key in
                            MediaPreviewTile(citation: cited, key: key, hosts: hosts, model: model) { hidden.insert(cited.path) }
                        }
                    }
                }
                // Media box, name and the tile's padding; fixed so loading never moves the transcript.
                .frame(height: 160 + 4 + label + 12)
                .padding(.top, 6)
                .accessibilityIdentifier("media-previews")
            } else {
                // Keeps the row listening for a reconnect.
                Color.clear.frame(height: 0)
            }
        }
        .onChange(of: hosts) { hidden.removeAll() }
    }
}

/// How a preview looks: the media box with its play button and duration, and the name below.
private struct MediaTileFace: View {
    let name: String
    let video: Bool
    /// Nil while loading.
    let thumbnail: MediaThumbnail?
    var offer = false

    var body: some View {
        let size = mediaBoxSize(thumbnail?.image?.size)
        VStack(alignment: .leading, spacing: 4) {
            box(mediaDurationLabel(thumbnail?.duration))
                .frame(width: size.width, height: size.height)
                .background(video && thumbnail != nil ? Color.black : VerdeTheme.mutedPanel)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(name).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.text)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: size.width, alignment: .leading)
        }
        .padding(6)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func box(_ duration: String?) -> some View {
        ZStack {
            if let image = thumbnail?.image { Image(uiImage: image).resizable().scaledToFit() }
            if offer {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 28))
                    Text("Tap to load").font(VerdeTheme.ui(11))
                }.foregroundStyle(VerdeTheme.subtle)
            } else if thumbnail == nil {
                ProgressView()
            } else if video {
                Image(systemName: "play.circle.fill").font(.system(size: 44))
                    .symbolRenderingMode(.palette).foregroundStyle(Color.white, Color.black.opacity(0.55))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomTrailing) {
            if video, let duration {
                Text(duration).font(VerdeTheme.ui(11)).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
        }
    }
}

struct MediaPreviewTile: View {
    let citation: FileCitation
    let key: String
    let hosts: String
    let model: TranscriptModel
    let hide: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openViewer) private var openViewer
    @Environment(\.openURL) private var openURL
    @State private var thumbnail: MediaThumbnail?
    @State private var offer = false
    @State private var full = false

    private var video: Bool { MediaKind.of(citation.path) == .video }
    private var name: String { basename(citation.path) }
    private var shown: MediaThumbnail? { thumbnail ?? MediaPreviewStore.shared.cached(key) }

    var body: some View {
        let duration = mediaDurationLabel(shown?.duration)
        Button { offer ? loadFull() : open() } label: {
            MediaTileFace(name: name, video: video, thumbnail: shown, offer: offer)
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(duration))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { offer ? loadFull() : open() }
        .accessibilityIdentifier("media-preview")
        .task(id: "\(key)#\(hosts)#\(full)") { await load() }
    }

    private func spoken(_ duration: String?) -> String {
        if offer { return "Load image \(name)" }
        return video ? "Play video \(name)" + (duration.map { ", \($0)" } ?? "") : "Image \(name)"
    }

    private func target() -> MediaTarget? {
        mediaTarget(citation, originHostID: model.browse.hostID, originWorkspaceID: model.workspaceID, slices: deviceSlices(model.browse))
    }

    private func loadFull() { offer = false; full = true }

    private func open() {
        if let openViewer, let target = target() {
            openViewer(ViewerRequest(citation: FileCitation(path: citation.path), hostID: target.hostID, workspaceID: target.workspaceID,
                                     hostLabel: target.hostLabel, play: video))
        } else if let url = citationURL(citation) { openURL(url) }
    }

    private func load() async {
        if let cached = MediaPreviewStore.shared.cached(key) { thumbnail = cached; return }
        guard let kind = MediaKind.of(citation.path), let target = target() else { hide(); return }
        let browse = model.browse.pinned(target.hostID)
        guard let session = browse.session, session.row?.phase == "ready", let host = session.host,
              let path = resolveFilePath(citation.path, root: browse.state.workspaces?.items.first { $0.workspace_id == target.workspaceID }?.path)
        else { hide(); return }
        let metered = model.browse.hosts.networkState?.metered == true
        let outcome = await MediaPreviewStore.shared.load(key: key, hostID: target.hostID, host: host, path: path, kind: kind,
                                                          metered: metered, full: full, maxPixel: 240 * displayScale)
        // Scrolled away: the next appearance starts over.
        guard !Task.isCancelled else { return }
        switch outcome {
        case .ready(let value): thumbnail = value
        case .tapToLoad: offer = true
        case .missing, .unavailable: hide()
        }
    }
}

/// A video the user attached: its file chip until the host has served the video, then a tile that
/// plays it. Any failure (an older host, a file no longer kept) leaves the chip.
struct AttachedVideoPreview: View {
    let browse: BrowseModel
    let workspaceID: String
    let attachment: ChatAttachment
    let path: String
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openViewer) private var openViewer
    @State private var thumbnail: MediaThumbnail?

    private var key: String { mediaCacheKey(hostID: browse.hostID, workspaceID: workspaceID, path: path, text: "") }
    private var phase: String { browse.session?.row?.phase ?? "" }

    var body: some View {
        Group {
            if let openViewer, let shown = thumbnail ?? MediaPreviewStore.shared.cached(key) {
                tile(shown, openViewer)
            } else {
                FileAttachmentChip(attachment: attachment)
            }
        }
        // Reconnecting tries again; nothing here opens a connection.
        .task(id: "\(key)#\(phase)") { await load() }
    }

    private func tile(_ shown: MediaThumbnail, _ openViewer: @escaping (ViewerRequest) -> Void) -> some View {
        let name = attachedVideoName(attachment)
        let open = {
            openViewer(ViewerRequest(citation: FileCitation(path: path), hostID: browse.hostID, workspaceID: workspaceID, play: true))
        }
        return Button(action: open) { MediaTileFace(name: name, video: true, thumbnail: shown) }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Play video \(name)" + (mediaDurationLabel(shown.duration).map { ", \($0)" } ?? ""))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityIdentifier("attached-video")
    }

    private func load() async {
        if let cached = MediaPreviewStore.shared.cached(key) { thumbnail = cached; return }
        guard let hostID = browse.hostID, phase == "ready", let host = browse.session?.host else { return }
        let outcome = await MediaPreviewStore.shared.load(key: key, hostID: hostID, host: host, path: path, kind: .video,
                                                          metered: browse.hosts.networkState?.metered == true, full: false, maxPixel: 240 * displayScale)
        guard !Task.isCancelled else { return }
        if case .ready(let value) = outcome { thumbnail = value }
    }
}
