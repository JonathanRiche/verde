import SwiftUI
import UIKit

/// Streams raw attachment bytes into `client_core`'s out-of-state blob store using
/// `draft_attachment_chunk` so files up to 25 MB never cross C ABI as one giant JSON payload.
func stageDraftAttachmentBytes(host: CoreHost, localID: String, data: Data) async throws {
    let chunkSize = SharedAttachmentSupport.stageChunkBytes
    var offset = 0
    while offset < data.count {
        let end = min(data.count, offset + chunkSize)
        try await stageDraftAttachmentChunk(host: host, localID: localID, offset: offset, data: data.subdata(in: offset..<end))
        offset = end
    }
}

func stageDraftAttachmentChunk(host: CoreHost, localID: String, offset: Int, data: Data) async throws {
    try await host.send(.draft_attachment_chunk(EventDraftAttachmentChunk(
        now_ms: 0, wall_time_ms: 0, local_id: localID, offset: UInt64(offset), data_base64: data.base64EncodedString()
    )))
}

/// Share destination picker + attached-files composer matching Android's ShareTargetSheet UX:
/// lists Companions + Recent chats across all paired hosts, pre-selects the user's last active
/// chat, shows removable attached images and PDF file chips, and lets the user add a message
/// before sending.
struct ShareTargetSheet: View {
    let batch: SharedShareBatch
    let hosts: HostsModel
    let browse: BrowseModel
    let roster: UnifiedCompanionRoster
    let lastActive: LastActiveChatRecord?
    let onSent: (ShareDestination) -> Void
    let onDismiss: () -> Void

    @State private var pickedID: String?
    @State private var items: [SharedShareItemManifest]
    @State private var message: String
    @State private var sending = false
    @State private var sendError: String?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var leftover = ShareLeftover()

    init(
        batch: SharedShareBatch,
        hosts: HostsModel,
        browse: BrowseModel,
        roster: UnifiedCompanionRoster,
        lastActive: LastActiveChatRecord?,
        onSent: @escaping (ShareDestination) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.batch = batch
        self.hosts = hosts
        self.browse = browse
        self.roster = roster
        self.lastActive = lastActive
        self.onSent = onSent
        self.onDismiss = onDismiss
        _items = State(initialValue: batch.items)
        _message = State(initialValue: batch.initialText)
    }

    private var destinations: ShareDestinationList {
        buildShareDestinations(slices: deviceSlices(browse), roster: roster, lastActive: lastActive)
    }

    private var selected: ShareDestination? {
        let all = destinations.companions + destinations.recentChats
        if let pickedID, let found = all.first(where: { $0.id == pickedID }) { return found }
        return destinations.defaultDestination
    }

    private var bannerText: String? {
        sendError ?? SharedShareQueue.formatIssues(batch.issues)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let bannerText {
                    Text(bannerText)
                        .font(VerdeTheme.ui(13))
                        .foregroundStyle(VerdeTheme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(VerdeTheme.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("share-error-banner")
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if destinations.isEmpty {
                            Text(hosts.rows.isEmpty
                                 ? "Pair a computer in verde to share files into a chat."
                                 : "Loading your companions and recent chats…")
                                .font(VerdeTheme.ui(14))
                                .foregroundStyle(VerdeTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 32)
                        } else {
                            if !destinations.companions.isEmpty {
                                Text("Companions")
                                    .font(VerdeTheme.ui(13, bold: true))
                                    .foregroundStyle(VerdeTheme.subtle)
                                    .padding(.top, 4)
                                ForEach(destinations.companions) { dest in
                                    destinationRow(dest)
                                }
                            }
                            if !destinations.recentChats.isEmpty {
                                Text("Recent chats")
                                    .font(VerdeTheme.ui(13, bold: true))
                                    .foregroundStyle(VerdeTheme.subtle)
                                    .padding(.top, destinations.companions.isEmpty ? 4 : 12)
                                ForEach(destinations.recentChats) { dest in
                                    destinationRow(dest)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                Divider().overlay(VerdeTheme.border)

                // Attached-files composer pinned to the bottom
                VStack(alignment: .leading, spacing: 10) {
                    if !items.isEmpty {
                        attachmentStrip
                    } else {
                        Text("No valid attachments left to send.")
                            .font(VerdeTheme.ui(12))
                            .foregroundStyle(VerdeTheme.subtle)
                    }

                    if let dest = selected {
                        HStack(spacing: 6) {
                            Text("To:")
                                .font(VerdeTheme.ui(12))
                                .foregroundStyle(VerdeTheme.subtle)
                            Text("\(dest.title) · \(dest.hostLabel)")
                                .font(VerdeTheme.ui(12, bold: true))
                                .foregroundStyle(VerdeTheme.text)
                                .lineLimit(1)
                            if pickedID == nil && dest.isLastActive {
                                Text("Last active")
                                    .font(VerdeTheme.ui(11, bold: true))
                                    .foregroundStyle(VerdeTheme.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(VerdeTheme.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }

                    HStack(alignment: .bottom, spacing: 8) {
                        TextField("Add a message…", text: $message, axis: .vertical)
                            .lineLimit(1...4)
                            .font(VerdeTheme.ui(15))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(VerdeTheme.border, lineWidth: 1))
                            .disabled(sending)
                            .accessibilityIdentifier("share-message-input")

                        let canSend = !sending && selected != nil && !items.isEmpty
                        Button {
                            guard let target = selected, !items.isEmpty else { return }
                            sending = true
                            sendError = nil
                            let currentItems = items
                            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task {
                                let err = await sendSharedBatch(
                                    hosts: hosts,
                                    batch: batch,
                                    destination: target,
                                    text: text,
                                    items: currentItems,
                                    leftover: leftover
                                )
                                sending = false
                                if let err {
                                    sendError = err
                                } else {
                                    onSent(target)
                                }
                            }
                        } label: {
                            Group {
                                if sending {
                                    ProgressView().tint(VerdeTheme.onAccent)
                                } else {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(canSend ? VerdeTheme.onAccent : VerdeTheme.disabledContent)
                                }
                            }
                            .frame(width: 44, height: 44)
                            .background(canSend ? VerdeTheme.accent : VerdeTheme.disabledFill, in: Circle())
                        }
                        .disabled(!canSend)
                        .accessibilityLabel("Send")
                        .accessibilityIdentifier("share-send-button")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(VerdeTheme.panel)
            }
            .background(VerdeTheme.background)
            .navigationTitle("Share to verde")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if !sending { onDismiss() } }
                        .disabled(sending)
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .task(id: batch.id) {
            await loadImageThumbnails()
        }
        .accessibilityIdentifier("share-target-sheet")
    }

    @ViewBuilder
    private func destinationRow(_ dest: ShareDestination) -> some View {
        let isSelected = selected?.id == dest.id
        Button {
            guard !sending else { return }
            pickedID = dest.id
            sendError = nil
        } label: {
            HStack(spacing: 10) {
                if let comp = dest.companion {
                    CompanionAvatar(
                        appearance: comp.appearance,
                        state: dest.available ? .idle : .blocked,
                        width: 32,
                        badges: false,
                        decorative: true
                    )
                } else {
                    Text(String(dest.title.prefix(1)).uppercased())
                        .font(VerdeTheme.ui(13, bold: true))
                        .foregroundStyle(VerdeTheme.text)
                        .frame(width: 32, height: 32)
                        .background(VerdeTheme.mutedPanel, in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(dest.title)
                            .font(VerdeTheme.ui(15, bold: isSelected))
                            .foregroundStyle(VerdeTheme.text)
                            .lineLimit(1)
                        if dest.isLastActive {
                            Text("Last active")
                                .font(VerdeTheme.ui(11))
                                .foregroundStyle(VerdeTheme.muted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(VerdeTheme.mutedPanel, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    Text(dest.subtitle)
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(dest.available ? VerdeTheme.subtle : VerdeTheme.warning)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VerdeTheme.accent)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                isSelected ? VerdeTheme.accent.opacity(0.16) : VerdeTheme.alternate,
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isSelected ? VerdeTheme.accent : VerdeTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("share-dest-\(dest.id)")
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(items) { item in
                    if item.kind == .image {
                        ZStack(alignment: .topTrailing) {
                            Group {
                                if let uiImage = thumbnails[item.id] {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    ZStack {
                                        VerdeTheme.alternate
                                        Image(systemName: "photo")
                                            .foregroundStyle(VerdeTheme.muted)
                                    }
                                }
                            }
                            .frame(width: 60, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(.top, 6)
                            .padding(.trailing, 6)

                            if !sending {
                                Button { items.removeAll { $0.id == item.id } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .foregroundStyle(VerdeTheme.text)
                                        .background(VerdeTheme.panel, in: Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(item.name)")
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            FileTypeBadge(badge: SharedAttachmentSupport.typeBadge(mime: item.mime, name: item.name))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(VerdeTheme.ui(12, bold: true))
                                    .foregroundStyle(VerdeTheme.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(SharedAttachmentSupport.formatFileSize(item.byteSize))
                                    .font(VerdeTheme.ui(11))
                                    .foregroundStyle(VerdeTheme.subtle)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: 160, alignment: .leading)
                            if !sending {
                                Button { items.removeAll { $0.id == item.id } } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(VerdeTheme.muted)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(item.name)")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.border, lineWidth: 1))
                    }
                }
            }
        }
    }

    private func loadImageThumbnails() async {
        var loaded: [String: UIImage] = [:]
        for item in batch.items where item.kind == .image {
            let url = batch.fileURL(for: item)
            if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                loaded[item.id] = img
            }
        }
        thumbnails = loaded
    }
}

/// Draft revisions, by destination, that this share left behind when it couldn't be sent: they hold
/// its own message and files, so trying again replaces them instead of adding to them.
final class ShareLeftover {
    var revisions: [String: String] = [:]
}

/// The draft's text, a blank line, then the shared message; just the one that isn't empty otherwise.
func sharedDraftText(_ draft: String, _ message: String) -> String {
    if message.isEmpty { return draft }
    var before = Substring(draft)
    while before.last?.isWhitespace == true { before.removeLast() }
    return before.isEmpty ? message : "\(before)\n\n\(message)"
}

/// Sends a shared batch to a chat. A chat with an unsent draft gets the message and files added to
/// that draft instead, and nothing is sent. Returns nil on success or an error for the user.
@MainActor
func sendSharedBatch(
    hosts: HostsModel,
    batch: SharedShareBatch,
    destination: ShareDestination,
    text: String,
    items: [SharedShareItemManifest],
    leftover: ShareLeftover = ShareLeftover()
) async -> String? {
    guard let host = hosts.session(destination.hostID)?.host else {
        return "Couldn't reach \(destination.hostLabel)."
    }
    let composerSelector = chatSelector("composer", destination.workspaceID, destination.threadID)
    let threadSelector = chatSelector("thread", destination.workspaceID, destination.threadID)

    // Ensure the thread is open so its persisted draft loads before attaching.
    do {
        try await host.send(.thread_open(EventThreadOpen(
            now_ms: 0,
            wall_time_ms: 0,
            intent_id: UUID().uuidString,
            workspace_id: destination.workspaceID,
            thread_id: destination.threadID
        )))
    } catch {
        return "Couldn't open that chat on \(destination.hostLabel)."
    }

    let initialComposer = await awaitShareComposerReady(host: host, selector: composerSelector)
    guard let initialComposer else {
        return "\(destination.hostLabel) is still connecting or offline. Try again once connected."
    }
    guard initialComposer.provider_ready else {
        return "\(destination.hostLabel) is offline. Connect and try again."
    }

    func isLeftover(_ view: ChatComposerView) -> Bool { leftover.revisions[destination.id] == view.draft.revision }
    func hasDraft(_ view: ChatComposerView) -> Bool {
        !isLeftover(view) && (!view.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !view.draft.attachments.isEmpty || view.reply != nil)
    }
    /// Why this draft can't be decided on yet; until the host answers, a message on its way still is the draft.
    func undecided(_ view: ChatComposerView) -> String? {
        if view.send_operation?.state == "pending" { return "\(destination.title) is still sending your last message. Try again in a moment." }
        return view.draft.persisted || isLeftover(view) ? nil : "Couldn't read your draft in \(destination.title). Open that chat and try again."
    }
    if let problem = undecided(initialComposer) { return problem }

    // Checked before any file is handed over: over a limit, the draft and the core's files stay as they are.
    let addingToDraft = hasDraft(initialComposer)
    let already = Set(initialComposer.draft.attachments.map(\.local_id))
    let newItems = addingToDraft ? items.filter { !already.contains($0.id) } : items
    if addingToDraft, already.count + newItems.count > SharedAttachmentSupport.maxItems {
        return "Your draft in \(destination.title) already has \(already.count) of the \(SharedAttachmentSupport.maxItems) attachments a message can have. Remove some and try again."
    }
    var totalBytes = initialComposer.draft.attachments.reduce(0) { $0 + (Int($1.byte_size) ?? 0) }
    var staged: [String] = []
    /// Not added: frees the files handed over for it, unless a draft holds them after all.
    func notAdded(_ message: String) async -> String {
        guard addingToDraft, !staged.isEmpty, let view = await queryShareComposer(host: host, selector: composerSelector) else { return message }
        for id in staged where !view.draft.attachments.contains(where: { $0.local_id == id }) {
            try? await host.send(.draft_attachment_chunk(EventDraftAttachmentChunk(now_ms: 0, wall_time_ms: 0, local_id: id, offset: 0, data_base64: "")))
        }
        return message
    }

    var inputs: [AttachmentInput] = []
    for item in newItems {
        let url = batch.fileURL(for: item)
        guard let raw = try? Data(contentsOf: url), !raw.isEmpty else {
            return await notAdded("Couldn't read \(item.name).")
        }
        let uploadData: Data
        let uploadMime: String
        let uploadName: String
        if item.kind == .image {
            guard let uiImage = UIImage(data: raw), let encoded = composerImage(uiImage) else {
                return await notAdded("Couldn't prepare \(item.name).")
            }
            uploadData = encoded
            uploadMime = "image/jpeg"
            uploadName = item.name.lowercased().hasSuffix(".jpg") || item.name.lowercased().hasSuffix(".jpeg")
                ? item.name : "\(item.name).jpg"
            LocalAttachmentPreviews.shared.put(item.id, encoded)
        } else {
            if raw.count > SharedAttachmentSupport.maxFileBytes {
                return await notAdded("\(item.name) is over the 25 MB limit.")
            }
            uploadData = raw
            uploadMime = item.mime
            uploadName = item.name
        }

        totalBytes += uploadData.count
        if addingToDraft, totalBytes > SharedAttachmentSupport.maxDraftBytes {
            return await notAdded("Your draft in \(destination.title) and these files are over 100 MB together. Remove some and try again.")
        }

        let b64: String
        if uploadData.count <= SharedAttachmentSupport.inlineThresholdBytes {
            b64 = uploadData.base64EncodedString()
        } else {
            staged.append(item.id)
            do {
                try await stageDraftAttachmentBytes(host: host, localID: item.id, data: uploadData)
            } catch {
                return await notAdded("Couldn't stage \(item.name).")
            }
            b64 = ""
        }
        inputs.append(AttachmentInput(
            local_id: item.id,
            name: uploadName,
            mime: uploadMime,
            byte_size: String(uploadData.count),
            bytes_base64: b64
        ))
    }

    // Handing the files over takes a while: decide on the draft as the core has it now.
    guard let composer = await awaitShareComposerReady(host: host, selector: composerSelector) else {
        return await notAdded("Couldn't attach files to that chat.")
    }
    if let problem = undecided(composer) { return await notAdded(problem) }
    if hasDraft(composer) {
        // What the draft already has goes back by reference (no bytes): the core keeps it, and the reply quote.
        let kept = composer.draft.attachments.map {
            AttachmentInput(local_id: $0.local_id, name: $0.name, mime: $0.mime, byte_size: $0.byte_size, bytes_base64: "")
        }
        let keptIDs = Set(kept.map(\.local_id))
        let addedBefore = batch.items.contains { keptIDs.contains($0.id) }
        let op = await dispatchShareIntent(host: host) { id in
            .draft_set(EventDraftSet(
                now_ms: 0,
                wall_time_ms: 0,
                intent_id: id,
                workspace_id: destination.workspaceID,
                thread_id: destination.threadID,
                text: addedBefore ? composer.draft.text : sharedDraftText(composer.draft.text, text),
                attachments: kept + inputs.filter { !keptIDs.contains($0.local_id) }
            ))
        }
        guard let op, op.state != "failed" else {
            return await notAdded(op?.error?.message ??
                "This doesn't fit in your draft in \(destination.title), so nothing was added. Shorten the message or remove a file.")
        }
        SharedDraftHandoff.put(host: destination.hostID, workspace: destination.workspaceID, thread: destination.threadID)
        return nil
    }

    let draftOp = await dispatchShareIntent(host: host) { id in
        .draft_set(EventDraftSet(
            now_ms: 0,
            wall_time_ms: 0,
            intent_id: id,
            workspace_id: destination.workspaceID,
            thread_id: destination.threadID,
            text: text,
            attachments: inputs
        ))
    }
    let updatedComposer = await queryShareComposer(host: host, selector: composerSelector) ?? composer
    leftover.revisions[destination.id] = updatedComposer.draft.revision
    guard let draftOp, draftOp.state != "failed" else {
        return draftOp?.error?.message ?? "Couldn't attach files to that chat."
    }

    let threadView = await queryShareThread(host: host, selector: threadSelector)
    // A finished turn stays on the view; only a live one takes a queued follow-up.
    let running = threadView?.turn.map { activeTurn($0.status) } ?? false
    let revision = updatedComposer.draft.revision

    let sendOp = await dispatchShareIntent(host: host) { id in
        if running {
            return .followup_submit(EventFollowupSubmit(
                now_ms: 0,
                wall_time_ms: 0,
                intent_id: id,
                workspace_id: destination.workspaceID,
                thread_id: destination.threadID,
                draft_revision: revision,
                kind: .queue
            ))
        } else {
            return .send(EventSend(
                now_ms: 0,
                wall_time_ms: 0,
                intent_id: id,
                workspace_id: destination.workspaceID,
                thread_id: destination.threadID,
                draft_revision: revision
            ))
        }
    }
    guard let sendOp, sendOp.state != "failed" else {
        return sendOp?.error?.message ?? "Couldn't send to \(destination.title)."
    }
    return nil
}

private func awaitShareComposerReady(host: CoreHost, selector: String) async -> ChatComposerView? {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while ContinuousClock.now < deadline {
        if let view = await queryShareComposer(host: host, selector: selector), view.draft.persisted, view.send_operation?.state != "pending" {
            return view
        }
        try? await Task.sleep(for: .milliseconds(60))
    }
    return await queryShareComposer(host: host, selector: selector)
}

private func queryShareComposer(host: CoreHost, selector: String) async -> ChatComposerView? {
    guard let bytes = try? await host.query(selector) else { return nil }
    return try? JSONDecoder().decode(ComposerQuery.self, from: bytes).data
}

private func queryShareThread(host: CoreHost, selector: String) async -> ChatThreadView? {
    guard let bytes = try? await host.query(selector) else { return nil }
    return try? JSONDecoder().decode(ThreadQuery.self, from: bytes).data
}

private func dispatchShareIntent(host: CoreHost, build: (String) -> Event) async -> Operation? {
    let id = UUID().uuidString
    do {
        try await host.send(build(id))
    } catch {
        return nil
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while ContinuousClock.now < deadline {
        if let bytes = try? await host.query("operations"),
           let op = try? JSONDecoder().decode(OperationsQuery.self, from: bytes).data?.items.first(where: { $0.intent_id == id }),
           op.state != "pending" {
            return op
        }
        try? await Task.sleep(for: .milliseconds(50))
    }
    if let bytes = try? await host.query("operations") {
        return try? JSONDecoder().decode(OperationsQuery.self, from: bytes).data?.items.first(where: { $0.intent_id == id })
    }
    return nil
}
