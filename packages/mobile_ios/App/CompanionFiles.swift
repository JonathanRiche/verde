import SwiftUI
import UIKit

/*
 * The companion screen's Files tab: the files and media shared in the companion's chat, newest
 * first, in pages (the core's `companion_files`, asked for with `companion_files_refresh` and
 * `companion_files_more`). Rows open what the chat opens for the same thing: the file viewer for
 * paths and attached videos, the image viewer for attached images. Thumbnails come from the chat's
 * loaders, for rows on screen only. File names and paths are user content and are never logged.
 */

// MARK: - Pure helpers

/// The raw value is the core's `shared_by`.
enum CompanionFilesFilter: String, CaseIterable {
    case all = "", companion, user

    func label(_ name: String) -> String {
        switch self {
        case .all: return "All"
        case .companion: return "From \(name)"
        case .user: return "From you"
        }
    }

    /// Title and detail of the empty list.
    func emptyText(_ name: String) -> (title: String, detail: String?) {
        switch self {
        case .all: return ("No files yet", "Files and media shared in this chat show up here.")
        case .companion: return ("Nothing from \(name) yet", nil)
        case .user: return ("Nothing from you yet", nil)
        }
    }
}

let companionFilesUnsupportedText = "Update Verde on this machine to see shared files."

/// Readable text for a failed read; the same wording as Android.
func companionFilesErrorText(_ code: String?) -> String {
    switch code {
    case "unsupported"?: return companionFilesUnsupportedText
    case "insufficient_scope"?: return "This device isn't allowed to do that on the computer."
    case "not_found"?: return "That companion was removed on another device."
    case "offline"?, "cancelled"?: return "Connect to the computer to see shared files."
    case "timeout"?: return "The computer didn't answer in time. Try again."
    default: return "Couldn't reach the computer. Try again."
    }
}

/// What a tap on a row opens.
enum CompanionFileOpen: Equatable {
    /// The file viewer or player on a known device. `path` is absolute, or an attached video's.
    case viewer(path: String, target: MediaTarget)
    /// Several other devices have the path: ask which one, as the chat does.
    case ask(path: String, candidates: [FileCitationTarget])
    /// An image a message carries: the chat's image viewer.
    case picture(workspaceID: String, threadID: String, messageID: String, index: Int)
}

/// One listed file. `open` is nil when it can't be opened.
struct CompanionFileRow: Identifiable {
    let file: CompanionSharedFile
    let media: MediaKind?
    let open: CompanionFileOpen?
    var id: String { file.key }
    var missing: Bool { file.state != "available" && file.state != "elsewhere" }
}

/// The rows to show, in the host's order. A file only another machine could have is left out unless
/// `elsewhere` finds it on a paired device.
func companionFileRows(_ files: [CompanionSharedFile], hostID: String, workspaceID: String,
                       elsewhere: (String) -> CompanionFileOpen?) -> [CompanionFileRow] {
    files.compactMap { file -> CompanionFileRow? in
        let open: CompanionFileOpen?
        switch (file.state, file.kind) {
        case ("elsewhere", "path"):
            guard let found = elsewhere(file.path) else { return nil }
            open = found
        case ("elsewhere", _):
            return nil
        case ("available", "path"):
            open = .viewer(path: file.path, target: MediaTarget(hostID: hostID, workspaceID: workspaceID, hostLabel: nil))
        case ("available", "image"):
            open = file.image_index.map {
                CompanionFileOpen.picture(workspaceID: file.workspace_id, threadID: file.local_thread_id, messageID: file.message_id, index: Int($0))
            }
        case ("available", "attachment"):
            // As in the chat, only attached videos have a player; other attachments are just listed.
            open = companionFileVideoPath(file).map {
                CompanionFileOpen.viewer(path: $0, target: MediaTarget(hostID: hostID, workspaceID: file.workspace_id, hostLabel: nil))
            }
        default:
            open = nil
        }
        return CompanionFileRow(file: file, media: companionFileMedia(file), open: open)
    }
}

/// The message attachment behind a file, as the chat's own helpers take it.
private func companionFileAttachment(_ file: CompanionSharedFile) -> ChatAttachment {
    ChatAttachment(local_id: "", name: file.name, mime: file.mime, byte_size: "")
}

private func companionFileVideoPath(_ file: CompanionSharedFile) -> String? {
    attachedVideoPath(companionFileAttachment(file), id: file.attachment_id, workspaceID: file.workspace_id, threadID: file.local_thread_id)
}

private func companionFileMedia(_ file: CompanionSharedFile) -> MediaKind? {
    if file.kind == "image" || file.mime.lowercased().hasPrefix("image/") { return .image }
    if let kind = MediaKind.of(file.name) { return kind }
    return file.kind == "attachment" && attachedVideoExtension(companionFileAttachment(file)) != nil ? .video : nil
}

/// Where another paired device keeps `path`, by the chat's own link rules; nil when none does.
func companionFileElsewhere(_ path: String, hostID: String, workspaceID: String, slices: [DeviceSlice]) -> CompanionFileOpen? {
    let others = slices.filter { $0.id != hostID }
    switch resolveFileCitation(FileCitation(path: path), originHostID: hostID, originWorkspaceID: workspaceID, slices: others) {
    case .ambiguous(_, let candidates):
        return .ask(path: path, candidates: candidates)
    case .direct(let found, let workspace, let label):
        // With no match the chat falls back to its own host, which doesn't serve this path.
        guard let found, found != hostID else { return nil }
        return .viewer(path: path, target: MediaTarget(hostID: found, workspaceID: workspace, hostLabel: label))
    }
}

/// The viewer request for a file on `target`, with the workspace there that holds it (for Edit).
func companionFileRequest(path: String, target: MediaTarget, play: Bool, slices: [DeviceSlice]) -> ViewerRequest {
    var workspaceID = target.workspaceID
    if !isAttachedVideoPath(path),
       case .direct(_, let found, _) = resolveFileCitation(FileCitation(path: path), originHostID: target.hostID, originWorkspaceID: workspaceID,
                                                           slices: slices.filter { $0.id == target.hostID }) {
        workspaceID = found
    }
    return ViewerRequest(citation: FileCitation(path: path), hostID: target.hostID, workspaceID: workspaceID, hostLabel: target.hostLabel, play: play)
}

/// Who shared it; nil when the host doesn't say.
func companionFileSender(_ file: CompanionSharedFile, name: String) -> String? {
    switch file.shared_by {
    case "companion": return name
    case "user": return "You"
    default: return file.sender_name.isEmpty ? nil : file.sender_name
    }
}

/// "Hazel · PNG · 120 KB · 2 h ago · Earlier conversation", without what isn't known.
func companionFileDetail(_ row: CompanionFileRow, name: String, nowMs: Int64) -> String {
    let file = row.file
    var parts: [String] = []
    if let who = companionFileSender(file, name: name) { parts.append(who) }
    if row.missing { return (parts + ["No longer available"]).joined(separator: " · ") }
    let type = SharedAttachmentSupport.typeBadge(mime: file.mime, name: file.name)
    if type != "FILE" { parts.append(type) }
    if let size = file.size {
        let text = SharedAttachmentSupport.formatFileSize(size)
        if !text.isEmpty { parts.append(text) }
    }
    if let at = file.shared_at_ms { parts.append(agoLabel(at, nowMs)) }
    if file.earlier { parts.append("Earlier conversation") }
    return parts.joined(separator: " · ")
}

/// What VoiceOver says: "Image x.png, from Hazel, 2 hours ago".
func companionFileLabel(_ row: CompanionFileRow, name: String, nowMs: Int64) -> String {
    let file = row.file
    let type: String
    switch row.media {
    case .image?: type = "Image"
    case .video?: type = "Video"
    case nil: type = "File"
    }
    var parts = ["\(type) \(file.name)"]
    if let who = companionFileSender(file, name: name) { parts.append(file.shared_by == "user" ? "from you" : "from \(who)") }
    if row.missing {
        parts.append("no longer available")
    } else {
        if let at = file.shared_at_ms { parts.append(companionFileSpokenAgo(at, nowMs)) }
        if file.earlier { parts.append("earlier conversation") }
    }
    return parts.joined(separator: ", ")
}

/// `agoLabel` in whole words.
func companionFileSpokenAgo(_ thenMs: Int64, _ nowMs: Int64) -> String {
    let minutes = max(0, nowMs - thenMs) / 60_000
    func count(_ value: Int64, _ unit: String) -> String { "\(value) \(unit)\(value == 1 ? "" : "s") ago" }
    if minutes < 1 { return "just now" }
    if minutes < 60 { return count(minutes, "minute") }
    if minutes < 24 * 60 { return count(minutes / 60, "hour") }
    return count(minutes / (24 * 60), "day")
}

/// Why a tapped image didn't open (the chat's thumbnail words).
func companionFilePictureProblem(_ phase: ThumbnailPhase) -> String? {
    switch phase {
    case .image, .loading: return nil
    case .unavailable: return "Preview unavailable"
    case .hostRefused: return "Update verde on this host to see images"
    case .retry: return "Couldn't load image"
    }
}

/// The preview cache key: a file shared again in a newer message is read again.
func companionFilePreviewKey(path: String, target: MediaTarget, messageID: String) -> String {
    mediaCacheKey(hostID: target.hostID, workspaceID: target.workspaceID, path: path, text: "companion-file|" + messageID)
}

/// The next page is due: the last rows are on screen, or there is nothing to scroll (a page can hold
/// only hidden rows). `lastVisible` is -1 when no row is on screen.
func companionFilesNearEnd(lastVisible: Int, shown: Int) -> Bool { lastVisible >= shown - 6 }

enum CompanionFilesPhase: Equatable { case loading, unsupported, empty, list, error(String) }

/// What the tab shows. `view` is this companion's with the chosen filter (nil before the core has it),
/// `shown` its visible rows and `supported` the host's, known whatever the core shows; `ready` is a
/// live connection, without which the host's capabilities aren't known.
func companionFilesPhase(_ view: CompanionFilesView?, supported: Bool?, shown: Int, ready: Bool, loadCode: String?) -> CompanionFilesPhase {
    if ready && supported == false { return .unsupported }
    if let view {
        if view.loaded {
            if shown > 0 { return .list }
            if let error = view.error { return .error(companionFilesErrorText(error.code)) }
            if !view.has_more && !view.loading { return .empty }
            // Every row so far is hidden, so the next page is on its way.
            return ready ? .loading : .error(companionFilesErrorText("offline"))
        }
        if view.loading { return .loading }
        if let error = view.error { return .error(companionFilesErrorText(error.code)) }
    }
    if let loadCode { return ready && loadCode == "unsupported" ? .unsupported : .error(companionFilesErrorText(loadCode)) }
    return ready ? .loading : .error(companionFilesErrorText("offline"))
}

/// Remembers where other devices keep `elsewhere` paths until a device or its workspaces change:
/// the list is drawn far more often than that.
final class CompanionFilePlaces {
    private var signature: [String] = []
    private var slices: [DeviceSlice] = []
    private var hostID = ""
    private var workspaceID = ""
    private var found: [String: CompanionFileOpen?] = [:]

    func update(_ slices: [DeviceSlice], hostID: String, workspaceID: String) {
        var next = [hostID, workspaceID]
        for slice in slices {
            let host = slice.state.host
            next += [slice.id, slice.label, host?.phase ?? "", host?.auth_state ?? "", host?.runtime_id ?? ""]
            next += host?.scopes ?? []
            for workspace in slice.state.workspaces?.items ?? [] {
                next += [workspace.workspace_id, workspace.label, workspace.path]
                for repository in workspace.repositories {
                    for binding in repository.bindings { next += [binding.runtime_id, binding.root_path, binding.availability] }
                }
            }
        }
        guard next != signature else { return }
        signature = next
        self.slices = slices
        self.hostID = hostID
        self.workspaceID = workspaceID
        found = [:]
    }

    func open(_ path: String) -> CompanionFileOpen? {
        if let known = found[path] { return known }
        let open = companionFileElsewhere(path, hostID: hostID, workspaceID: workspaceID, slices: slices)
        found.updateValue(open, forKey: path)
        return open
    }
}

/// The rows on screen. Not observed: scrolling must not redraw the list.
final class CompanionFilesOnScreen {
    private var keys: Set<String> = []
    // The list is rebuilt for another filter; its rows appear before the old ones have gone.
    private func key(_ row: CompanionFileRow, _ visit: Int) -> String { "\(visit):" + row.id }

    func add(_ row: CompanionFileRow, visit: Int) { keys.insert(key(row, visit)) }
    func remove(_ row: CompanionFileRow, visit: Int) { keys.remove(key(row, visit)) }
    func last(in rows: [CompanionFileRow], visit: Int) -> Int { rows.lastIndex { keys.contains(key($0, visit)) } ?? -1 }
}

// MARK: - State

/// One companion's Files tab: the filter and the calls in flight. Each host and companion has its
/// own, so a late answer can't reach another companion's screen.
@MainActor @Observable
final class CompanionFilesState {
    /// Sends one call; returns its failure code, nil on success.
    typealias Perform = @MainActor (CompanionMethod, [String: JSONValue]) async -> String?
    /// The core's `companion_files` view as it is now.
    typealias Read = @MainActor () async -> CompanionFilesView?

    let companionID: String
    @ObservationIgnored private let perform: Perform
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let step: Duration
    @ObservationIgnored private let patience: Duration

    private(set) var filter = CompanionFilesFilter.all
    /// Changes with the filter; an answer for an earlier one doesn't touch the screen.
    private(set) var visit = 0
    /// Why the last request for the first page failed.
    private(set) var loadCode: String?
    /// Why the last request for a later page failed; the next one waits for Retry.
    private(set) var moreCode: String?
    /// The last request was for a later page, so an error belongs at the end of the list.
    private(set) var askedMore = false
    /// How many screens show the tab. The one it moves to can appear before the old one goes.
    private(set) var screens = 0
    /// The visit whose pages are being loaded.
    @ObservationIgnored private var filling: Int?

    init(companionID: String, step: Duration = .milliseconds(150), patience: Duration = .seconds(20),
         perform: @escaping Perform, read: @escaping Read) {
        self.companionID = companionID
        self.step = step
        self.patience = patience
        self.perform = perform
        self.read = read
    }

    private var id: JSONValue { .string(companionID) }

    /// The core's view when it is this companion's with the chosen filter.
    func mine(_ view: CompanionFilesView?) -> CompanionFilesView? {
        guard let view, view.companion_id == companionID, view.shared_by == filter.rawValue else { return nil }
        return view
    }

    func appeared() { screens += 1 }
    func disappeared() { screens -= 1 }

    func pick(_ next: CompanionFilesFilter) {
        guard next != filter else { return }
        filter = next
        visit += 1
        loadCode = nil
        moreCode = nil
        askedMore = false
    }

    /// Reads the first page (again).
    func load() async {
        let sent = visit
        loadCode = nil
        moreCode = nil
        askedMore = false
        let code = await perform(.filesRefresh, ["id": id, "shared_by": .string(filter.rawValue)])
        guard visit == sent, !Task.isCancelled else { return }
        loadCode = code
    }

    /// Loads later pages, one at a time, for as long as `due` says of the core's current view that the
    /// screen needs more. Stops at a failure; `retry` then asks for the failed page again.
    func fill(retry: Bool = false, due: @MainActor (CompanionFilesView) -> Bool) async {
        guard filling != visit else { return }
        let sent = visit
        filling = sent
        defer { if filling == sent { filling = nil } }
        if retry { moreCode = nil }
        var forced = retry
        while visit == sent, screens > 0 {
            guard let view = await settled(), visit == sent, view.loaded, view.has_more, !view.loading, !view.loading_more else { return }
            guard forced || (moreCode == nil && view.error == nil && due(view)) else { return }
            forced = false
            askedMore = true
            let code = await perform(.filesMore, ["id": id])
            // A refresh meanwhile overtook this page: its "cancelled" is no failure to show.
            guard visit == sent, askedMore else { return }
            if let code { moreCode = code; return }
        }
    }

    /// The core's view once no later page is in flight; nil when it shows something else.
    private func settled() async -> CompanionFilesView? {
        let deadline = ContinuousClock.now.advanced(by: patience)
        while true {
            guard let view = mine(await read()) else { return nil }
            if !view.loading_more || Task.isCancelled || ContinuousClock.now >= deadline { return view }
            try? await Task.sleep(for: step)
        }
    }
}

extension CompanionModel {
    /// `companion_files` for the companion and filter last asked for. The list can be long and is
    /// drawn often, so one snapshot is decoded once.
    var filesView: CompanionFilesView? {
        guard let id = browse.hostID, let data = browse.hosts.session(id)?.store.snapshots["companion_files"] else { return nil }
        if let known = filesDecoded, known.data == data { return known.view }
        let view = panel("companion_files", CompanionFilesView.self)
        filesDecoded = (data, view)
        return view
    }

    /// The Files tab's state for `id` on the current host. Its calls fail once another host is selected.
    func filesState(for id: String) -> CompanionFilesState {
        let hostID = browse.hostID
        let key = (hostID ?? "") + "\n" + id
        if let state = filesStates[key] { return state }
        let state = CompanionFilesState(companionID: id, perform: { [weak self] method, params in
            guard let self, self.browse.hostID == hostID else { return "offline" }
            return await self.performCode(method, params)
        }, read: { [weak self] in
            guard let self, self.browse.hostID == hostID else { return nil }
            return await self.currentFilesView()
        })
        filesStates[key] = state
        return state
    }

    /// Asked of the core itself: a receipt can arrive before the published snapshot has caught up.
    private func currentFilesView() async -> CompanionFilesView? {
        guard let id = browse.hostID, let host = browse.hosts.session(id)?.host,
              let data = try? await host.query("companion_files"),
              let query = try? JSONDecoder().decode(CompanionFilesQuery.self, from: data) else { return filesView }
        return query.data
    }
}

// MARK: - Files tab

struct CompanionFilesPanel: View {
    let model: CompanionModel
    let row: CompanionRow
    let state: CompanionFilesState
    /// The filter this screen has read. Coming back from an opened file must not read again: the
    /// pages already loaded and the place in the list stay.
    @State private var asked: CompanionFilesFilter?
    @State private var onScreen = CompanionFilesOnScreen()
    @State private var places = CompanionFilePlaces()
    @State private var now = Date()
    @State private var file: ViewerRequest?
    @State private var choice: AmbiguousFileChoice?

    private struct Ask: Equatable { let filter: CompanionFilesFilter; let ready: Bool }
    /// Whatever can make the next page due, besides scrolling.
    private struct Need: Equatable {
        let visit: Int, files: Int, shown: Int, screens: Int
        let ready: Bool, loaded: Bool, loading: Bool, loadingMore: Bool, more: Bool, failed: Bool
    }

    private var browse: BrowseModel { model.browse }
    private var ready: Bool { browse.state.host?.phase == "ready" }

    var body: some View {
        let shared = model.filesView
        let view = state.mine(shared)
        let rows = self.rows(view)
        let phase = companionFilesPhase(view, supported: shared?.supported, shown: rows.count, ready: ready, loadCode: state.loadCode)
        VStack(spacing: 0) {
            if phase != .unsupported { filters }
            list(phase, view: view, rows: rows)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { state.appeared() }
        .onDisappear { state.disappeared() }
        .task(id: Ask(filter: state.filter, ready: ready)) { await read() }
        .task {
            // "2 h ago" keeps up while the tab is open.
            while !Task.isCancelled {
                now = Date()
                try? await Task.sleep(for: .seconds(relativeTimeRefresh))
            }
        }
        .onChange(of: need(view, shown: rows.count), initial: true) { _, _ in fillIfDue(rows) }
        .modifier(CompanionFileOpener(browse: browse, file: $file, choice: $choice))
    }

    // MARK: What to load

    /// Reads the first page when the tab opens, for another filter, and after a reconnect if it never arrived.
    private func read() async {
        guard ready else { return }
        if asked == state.filter, let view = state.mine(model.filesView), view.loaded || view.loading { return }
        asked = state.filter
        await state.load()
    }

    private func rows(_ view: CompanionFilesView?) -> [CompanionFileRow] {
        guard let view, let hostID = browse.hostID else { return [] }
        let workspaceID = model.workspace(of: row) ?? ""
        if view.files.contains(where: { $0.state == "elsewhere" }) {
            places.update(deviceSlices(browse), hostID: hostID, workspaceID: workspaceID)
        }
        return companionFileRows(view.files, hostID: hostID, workspaceID: workspaceID) { places.open($0) }
    }

    private func need(_ view: CompanionFilesView?, shown: Int) -> Need {
        Need(visit: state.visit, files: view?.files.count ?? 0, shown: shown, screens: state.screens, ready: ready,
             loaded: view?.loaded ?? false, loading: view?.loading ?? false, loadingMore: view?.loading_more ?? false,
             more: view?.has_more ?? false, failed: view?.error != nil)
    }

    private func nearEnd(_ rows: [CompanionFileRow]) -> Bool {
        companionFilesNearEnd(lastVisible: onScreen.last(in: rows, visit: state.visit), shown: rows.count)
    }

    /// `rows` are the drawn ones; the core's own answer then decides about each further page.
    private func fillIfDue(_ rows: [CompanionFileRow]) {
        guard ready, let view = state.mine(model.filesView), view.loaded, view.has_more, !view.loading, !view.loading_more,
              view.error == nil, state.moreCode == nil, nearEnd(rows) else { return }
        Task { await state.fill { due($0) } }
    }

    private func due(_ view: CompanionFilesView) -> Bool { ready && nearEnd(rows(view)) }

    private func retry() {
        Task { if state.askedMore { await state.fill(retry: true) { due($0) } } else { await state.load() } }
    }

    private func open(_ row: CompanionFileRow) {
        switch row.open {
        case .viewer(let path, let target)?:
            file = companionFileRequest(path: path, target: target, play: row.media == .video, slices: deviceSlices(browse))
        case .ask(let path, let candidates)?:
            choice = AmbiguousFileChoice(citation: FileCitation(path: path), candidates: candidates)
        // An attached image opens from its own row.
        case .picture?, nil: break
        }
    }

    // MARK: Layout

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CompanionFilesFilter.allCases, id: \.self) { filter in filterChip(filter) }
            }
            .padding(.horizontal, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Show files")
    }

    private func filterChip(_ filter: CompanionFilesFilter) -> some View {
        let selected = filter == state.filter
        return Button { state.pick(filter) } label: {
            Text(filter.label(row.name)).font(VerdeTheme.ui(13, bold: selected)).lineLimit(1)
                .foregroundStyle(selected ? VerdeTheme.text : VerdeTheme.muted)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(selected ? VerdeTheme.mutedPanel : Color.clear, in: Capsule())
                .overlay(Capsule().stroke(VerdeTheme.border))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("companion-files-filter-\(filter)")
    }

    private func list(_ phase: CompanionFilesPhase, view: CompanionFilesView?, rows: [CompanionFileRow]) -> some View {
        List {
            switch phase {
            case .loading:
                spinner(0)
            case .unsupported:
                Text(companionFilesUnsupportedText).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("companion-files-unsupported")
            case .empty:
                emptyNote
            case .error(let text):
                failure(text)
            case .list:
                files(view, rows: rows)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await state.load() }
        // Another filter starts at the top.
        .id(state.visit)
        .accessibilityIdentifier("companion-files")
    }

    @ViewBuilder private func files(_ view: CompanionFilesView?, rows: [CompanionFileRow]) -> some View {
        let code = view?.error?.code
        let visit = state.visit
        if let code, !state.askedMore { failure(companionFilesErrorText(code)) }
        ForEach(rows) { item in
            CompanionFileRowView(row: item, browse: browse, name: row.name, nowMs: Int64(now.timeIntervalSince1970 * 1000)) { open(item) }
                .onAppear {
                    onScreen.add(item, visit: visit)
                    fillIfDue(rows)
                }
                .onDisappear { onScreen.remove(item, visit: visit) }
        }
        if view?.loading_more == true {
            spinner(rows.count)
        } else if state.askedMore, let code = code ?? state.moreCode {
            failure(companionFilesErrorText(code))
        }
    }

    /// `rows` tells one spinner from the next: a list doesn't restart one it has already shown.
    private func spinner(_ rows: Int) -> some View {
        ProgressView().frame(maxWidth: .infinity, minHeight: 44).padding(.vertical, 12)
            .id("companion-files-loading-\(rows)")
            .listRowSeparator(.hidden)
            .accessibilityLabel("Loading files")
    }

    private var emptyNote: some View {
        let text = state.filter.emptyText(row.name)
        return VStack(alignment: .leading, spacing: 4) {
            Text(text.title).foregroundStyle(text.detail == nil ? VerdeTheme.muted : VerdeTheme.text)
            if let detail = text.detail { Text(detail).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted) }
        }
        .textSelection(.enabled)
        .listRowSeparator(.hidden)
        .accessibilityIdentifier("companion-files-empty")
    }

    private func failure(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(text).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
            Button(action: retry) {
                Text("Retry").font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.accent)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("companion-files-retry")
        }
        .listRowSeparator(.hidden)
    }
}

/// The file sheet and the "which device" question, as in the chat.
private struct CompanionFileOpener: ViewModifier {
    let browse: BrowseModel
    @Binding var file: ViewerRequest?
    @Binding var choice: AmbiguousFileChoice?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Choose device for \(choice.map { basename($0.citation.path) } ?? "file")",
                isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                titleVisibility: .visible,
                presenting: choice
            ) { shown in
                ForEach(shown.candidates) { target in
                    Button(label(target)) {
                        file = ViewerRequest(citation: shown.citation, hostID: target.hostID, workspaceID: target.workspaceID,
                                             hostLabel: target.hostLabel, play: MediaKind.of(shown.citation.path) == .video)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .accessibleSheet(item: $file) { request in
                FileViewer(browse: request.hostID.map { browse.pinned($0) } ?? browse, workspaceID: request.workspaceID ?? "",
                           citation: request.citation, hostLabel: request.hostLabel, autoplay: request.play)
            }
    }

    private func label(_ target: FileCitationTarget) -> String {
        [target.hostLabel, target.workspaceLabel, target.offline ? "Offline" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Rows

/// Points on the thumbnail's longer side when read: the 56-point square crops wide pictures.
private let companionFileThumbnailLength: CGFloat = 120

private struct CompanionFileRowView: View {
    let row: CompanionFileRow
    let browse: BrowseModel
    let name: String
    let nowMs: Int64
    let action: () -> Void
    /// Asked for by a tap: only then does a picture that can't load say why.
    @State private var tapped = false

    var body: some View {
        // Read here, not in `face`, which runs in another view's body.
        let asked = tapped
        switch row.open {
        case .picture(let workspaceID, let threadID, let messageID, let index)?:
            AttachmentThumbnail(browse: browse, workspaceID: workspaceID, threadID: threadID, messageID: messageID, index: index,
                                attachment: companionFileAttachment(row.file), longest: companionFileThumbnailLength,
                                face: { phase, image, show in
                AnyView(CompanionFileFace(row: row, name: name, nowMs: nowMs, image: image, loading: asked && phase == .loading,
                                          problem: asked ? companionFilePictureProblem(phase) : nil) {
                    tapped = true
                    show()
                })
            })
        case .viewer(let path, let target)?:
            CompanionFilePreviewRow(row: row, path: path, target: target, browse: browse, name: name, nowMs: nowMs, action: action)
        case .ask?:
            CompanionFileFace(row: row, name: name, nowMs: nowMs, action: action)
        case nil:
            CompanionFileFace(row: row, name: name, nowMs: nowMs)
        }
    }
}

/// A file read by path, or an attached video: its preview comes from the loader behind the chat's tiles.
private struct CompanionFilePreviewRow: View {
    let row: CompanionFileRow
    let path: String
    let target: MediaTarget
    let browse: BrowseModel
    let name: String
    let nowMs: Int64
    let action: () -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    private var key: String { companionFilePreviewKey(path: path, target: target, messageID: row.file.message_id) }

    var body: some View {
        let phase = browse.pinned(target.hostID).session?.row?.phase ?? ""
        CompanionFileFace(row: row, name: name, nowMs: nowMs, image: image ?? MediaPreviewStore.shared.cached(key)?.image, action: action)
            // Reconnecting tries again; nothing here opens a connection.
            .task(id: "\(key)#\(phase)") { await load() }
    }

    private func load() async {
        guard let kind = MediaKind.of(path) else { return }
        if let cached = MediaPreviewStore.shared.cached(key) { image = cached.image; return }
        guard let session = browse.pinned(target.hostID).session, session.row?.phase == "ready", let host = session.host else { return }
        // Rows flung past are never fetched.
        try? await Task.sleep(for: attachmentSettle)
        guard !Task.isCancelled else { return }
        let outcome = await MediaPreviewStore.shared.load(key: key, hostID: target.hostID, host: host, path: path, kind: kind,
                                                          metered: browse.hosts.networkState?.metered == true, full: false,
                                                          maxPixel: companionFileThumbnailLength * displayScale)
        guard !Task.isCancelled else { return }
        if case .ready(let value) = outcome { image = value.image }
    }
}

/// How a row looks: the 56-point picture or icon, the name and the second line.
private struct CompanionFileFace: View {
    let row: CompanionFileRow
    let name: String
    let nowMs: Int64
    var image: UIImage? = nil
    var loading = false
    /// Why the tapped image didn't open, in place of the second line.
    var problem: String? = nil
    /// Nil for a row that opens nothing.
    var action: (() -> Void)? = nil

    var body: some View {
        let label = companionFileLabel(row, name: name, nowMs: nowMs) + (problem.map { ", " + $0 } ?? "")
        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .hoverEffect()
                .accessibilityLabel(label)
                .accessibilityHint("Opens it.")
                .accessibilityIdentifier("companion-file-row")
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityIdentifier("companion-file-row")
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            thumbnail
            VStack(alignment: .leading, spacing: 2) {
                Text(row.file.name).font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.text)
                    .lineLimit(1).truncationMode(.middle)
                Text(problem ?? companionFileDetail(row, name: name, nowMs: nowMs))
                    .font(VerdeTheme.ui(12)).foregroundStyle(problem == nil ? VerdeTheme.muted : VerdeTheme.warning).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .opacity(row.missing ? 0.55 : 1)
    }

    private var thumbnail: some View {
        let video = row.media == .video && !row.missing
        return ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 56, height: 56)
            } else if loading {
                ProgressView()
            } else if !video {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(VerdeTheme.muted)
            }
            if video {
                Image(systemName: "play.circle.fill").font(.system(size: 24))
                    .symbolRenderingMode(.palette).foregroundStyle(Color.white, Color.black.opacity(0.55))
            }
        }
        .frame(width: 56, height: 56)
        .background(video ? Color.black : VerdeTheme.mutedPanel)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private var icon: String {
        switch row.media {
        case .image?: return "photo"
        case .video?: return "film"
        case nil: return "doc.text"
        }
    }
}
