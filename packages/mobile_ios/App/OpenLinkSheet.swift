import SwiftUI

struct PendingVerdeLink: Identifiable { let id: String }

/// `verde://links/open?slug=<slug>` or the Universal Link `https://verdeai.link/open/<slug>`.
func isVerdeLink(_ url: URL) -> Bool {
    url.scheme == "verde" && url.host == "links" || url.scheme == "https" && url.host == "verdeai.link"
}

private let verdeLinkWebRoute = "https://verdeai.link/open/"

func verdeLinkSlug(_ url: URL) -> String? {
    let text = url.absoluteString
    let slug: String?
    if text.hasPrefix("verde://links/open?") {
        let slugs = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "slug" } ?? []
        slug = slugs.count == 1 ? slugs[0].value : nil
    } else if text.hasPrefix(verdeLinkWebRoute) {
        slug = String(text.dropFirst(verdeLinkWebRoute.count).prefix { $0 != "?" && $0 != "#" })
    } else {
        slug = nil
    }
    // Ten random characters, or `<name>-<eight random characters>`; mirrors the Verde Links server.
    guard let slug,
          slug.range(of: #"^(?:[a-km-np-z2-9]{10}|(?=.{10,49}\z)[a-z0-9]+(?:-[a-z0-9]+)*-[a-km-np-z2-9]{8})\z"#, options: .regularExpression) != nil else { return nil }
    return slug
}

struct OpenLinkSheet: View {
    let slug: String
    let hosts: HostsModel
    let browse: BrowseModel
    let pair: () -> Void
    let opened: (String, OpenedLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String?
    @State private var opening: String?
    @State private var error: String?

    var body: some View {
        let url = "https://\(slug).verdeai.link/"
        let rows = hosts.rows
        let paired = rows.filter { $0.view?.auth_state == "paired" }.map(\.saved)
        let target = paired.first { $0.id == (selected ?? hosts.active) } ?? paired.first
        ScrollView {
            VStack(spacing: 14) {
                Text("Open in Verde").font(VerdeTheme.ui(22, bold: true)).accessibilityAddTraits(.isHeader)
                LinkDetail(text: url)
                if hosts.loading || opening != nil || rows.contains(where: { !$0.fatal && ($0.view == nil || $0.view?.auth_state == "loading") }) {
                    ProgressView()
                } else if let target {
                    if paired.count > 1 {
                        Picker("Computer", selection: Binding(get: { target.id }, set: { selected = $0; error = nil })) {
                            ForEach(paired, id: \.id) { host in Text(host.label).tag(host.id) }
                        }
                        .pickerStyle(.menu)
                        .hoverEffect(.highlight)
                    }
                    Button("Open on \(target.label)") { error = nil; opening = target.id }
                        .buttonStyle(PrimaryButtonStyle()).hoverEffect(.highlight)
                } else {
                    Button("Pair a computer to open links", action: pair)
                        .buttonStyle(PrimaryButtonStyle()).hoverEffect(.highlight)
                    Button("Copy link") { UIPasteboard.general.string = url }
                        .buttonStyle(TonalButtonStyle()).hoverEffect(.highlight)
                }
                if let error { LinkDetail(text: error, color: VerdeTheme.danger) }
                LinkDetail(text: "Files are copied into a new folder on your computer. Nothing runs automatically.")
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).hoverEffect(.highlight)
            }
            .padding(24)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(VerdeTheme.panel)
        .tint(VerdeTheme.accent)
        .task(id: opening) {
            guard let host = opening else { return }
            let manage = ManageModel(browse: browse.pinned(host))
            await manage.start()
            guard !Task.isCancelled else { return }
            let result = await manage.openLink(slug)
            guard !Task.isCancelled else { return }
            if let result { opened(host, result) }
            else { error = manage.notice ?? "Check your workspaces before trying again."; opening = nil }
        }
    }
}

/// UITextView supports selecting individual words and ranges as well as copying the whole message.
private struct LinkDetail: UIViewRepresentable {
    let text: String
    var color: Color = VerdeTheme.muted

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textAlignment = .center
        view.font = .preferredFont(forTextStyle: .subheadline)
        view.adjustsFontForContentSizeCategory = true
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.textColor = UIColor(color)
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}
