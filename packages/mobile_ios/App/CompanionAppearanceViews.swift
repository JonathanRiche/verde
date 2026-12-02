import SwiftUI

/*
 * Companions v2 pickers (mockup v3 §2, §2b and §6): the Appearance sheet (Look / Shape / Color),
 * the create flow, autonomy and workspace scope. Pure UI over `CompanionModel`; names are user
 * content and never logged.
 */

enum CompanionAppearanceTab: String, Hashable { case look, shape, color }

/// The tabs for `look`: Shape only for Cubby.
func companionAppearanceTabs(_ look: CompanionLook) -> [CompanionAppearanceTab] {
    look == .cubby ? [.look, .shape, .color] : [.look, .color]
}

/// "Cubby · Hexagon · Auto · follows theme" under the preview.
func companionAppearanceCaption(_ appearance: CompanionAppearance, matchTheme: Bool) -> String {
    var parts = [appearance.look.label]
    if appearance.look == .cubby { parts.append(appearance.shape.label) }
    switch appearance.color {
    case .auto: parts.append(matchTheme ? "Auto · follows theme" : "Auto · Original (theme matching off)")
    case .original: parts.append("Original colors")
    case .hex(let value): parts.append("Custom \(value)")
    }
    return parts.joined(separator: " · ")
}

/// A selectable tile: the avatar with its label, outlined when chosen.
private struct PickerTile: View {
    let appearance: CompanionAppearance
    let title: String
    let selected: Bool
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                CompanionAvatar(appearance: appearance, width: size, badges: false, decorative: true)
                    .padding(.top, 4)
                Text(title).font(VerdeTheme.ui(11, bold: selected)).foregroundStyle(selected ? VerdeTheme.text : VerdeTheme.subtle)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 4)
            .background(selected ? VerdeTheme.user : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? VerdeTheme.accent : Color.clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The nine looks, Cubby first.
struct CompanionLookGrid: View {
    @Binding var appearance: CompanionAppearance
    var columns = 5

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
            ForEach(CompanionLook.allCases) { look in
                PickerTile(appearance: CompanionAppearance(look: look, shape: appearance.shape, color: appearance.color), title: look.label, selected: appearance.look == look) { appearance.look = look }
            }
        }
    }
}

/// Cubby's fourteen shapes.
struct CubbyShapeGrid: View {
    @Binding var appearance: CompanionAppearance

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
            ForEach(CubbyShape.allCases) { shape in
                let shown = CompanionAppearance(look: .cubby, shape: shape, color: appearance.color)
                PickerTile(appearance: shown, title: shape.label, selected: appearance.shape == shape, size: 40) { appearance.shape = shape }
            }
        }
    }
}

/// Auto, Original, the 12 swatches and Reset.
struct CompanionColorPicker: View {
    @Binding var color: CompanionColorChoice
    let matchTheme: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Auto follows your theme\(matchTheme ? "" : " (theme matching is off in Settings, so Auto uses Original)"). Original keeps Verde's colors.")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 8) {
                swatch(.auto, label: "Auto, follows your theme. Default") {
                    Circle().fill(AngularGradient(colors: [VerdeTheme.accent, VerdeTheme.warning, VerdeTheme.danger, Color(hex: 0x5aa9ff), VerdeTheme.accent],
                                                  center: .center))
                        .overlay(Text("A").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white).shadow(radius: 1))
                }
                swatch(.original, label: "Original colors") {
                    Circle().fill(AngularGradient(colors: [Color(hex: 0x50c878), Color(hex: 0x50c878), Color(hex: 0xfbbf24), Color(hex: 0xfbbf24)],
                                                  center: .center))
                        .overlay(Text("O").font(.system(size: 11, weight: .heavy)).foregroundStyle(Color(hex: 0x111111)))
                }
                ForEach(companionColorSwatches, id: \.self) { hex in
                    swatch(.hex(hex), label: companionSwatchName(hex)) {
                        Circle().fill(ArtColor(hexString: hex)?.color ?? .gray)
                    }
                }
            }
            Button("Reset to default (Auto)") { color = .auto }
                .font(VerdeTheme.ui(13)).foregroundStyle(Color(hex: 0x5aa9ff))
                .frame(minHeight: 44)
                .disabled(color == .auto)
                .accessibilityIdentifier("companion-color-reset")
        }
    }

    private func swatch<Fill: View>(_ choice: CompanionColorChoice, label: String, @ViewBuilder fill: () -> Fill) -> some View {
        let selected = color == choice
        return Button { color = choice } label: {
            fill()
                .frame(width: 28, height: 28)
                .padding(3)
                .overlay(Circle().stroke(selected ? VerdeTheme.muted : Color.clear, lineWidth: 2))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Edit › Appearance: a live preview and the Look / Shape / Color tabs. Done hands the choice back.
struct CompanionAppearanceSheet: View {
    let initial: CompanionAppearance
    let apply: (CompanionAppearance) -> Void
    @State private var draft: CompanionAppearance
    @State private var tab: CompanionAppearanceTab
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true

    init(initial: CompanionAppearance, apply: @escaping (CompanionAppearance) -> Void) {
        self.initial = initial
        self.apply = apply
        _draft = State(initialValue: initial)
        _tab = State(initialValue: initial.look == .cubby ? .shape : .color)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    Picker("Section", selection: $tab) {
                        ForEach(companionAppearanceTabs(draft.look), id: \.self) { tab in
                            Text(tab.rawValue.prefix(1).uppercased() + tab.rawValue.dropFirst()).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("companion-appearance-tabs")
                    CompanionAvatar(appearance: draft, width: 120, label: "Preview", badges: false)
                        .padding(.vertical, 8)
                    Text(companionAppearanceCaption(draft, matchTheme: matchTheme))
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle).multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Group {
                        switch tab {
                        case .look: CompanionLookGrid(appearance: $draft)
                        case .shape: CubbyShapeGrid(appearance: $draft)
                        case .color: CompanionColorPicker(color: $draft.color, matchTheme: matchTheme)
                        }
                    }
                    .padding(12)
                    .background(VerdeTheme.background, in: RoundedRectangle(cornerRadius: 16))
                    if draft.look != .cubby {
                        Text("Shapes are only offered for the Cubby look.").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .background(VerdeTheme.panel)
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Done", bold: true) { apply(draft); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            // Picking Cubby opens its shapes; leaving Cubby leaves the Shape tab.
            .onChange(of: draft.look) { _, look in
                if look == .cubby { tab = .shape } else if tab == .shape { tab = .look }
            }
        }
        .tint(VerdeTheme.accent)
    }
}

/// Careful / Steady / Autonomous with the chosen one's meaning.
struct CompanionAutonomyPicker: View {
    @Binding var autonomy: CompanionAutonomy

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("How independent?", selection: $autonomy) {
                ForEach(CompanionAutonomy.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(autonomy.detail).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
        }
    }
}

/// "Works across": All workspaces (default, new ones too) or Only selected… with a checklist.
struct CompanionScopeEditor: View {
    @Binding var scope: CompanionScope
    @Binding var selected: Set<String>
    let workspaces: [Workspace]

    var body: some View {
        Picker("Works across", selection: $scope) {
            Text("All workspaces").tag(CompanionScope.all)
            Text("Only selected…").tag(CompanionScope.selected)
        }
        .pickerStyle(.inline)
        .labelsHidden()
        if scope == .selected {
            if workspaces.isEmpty {
                Text("No workspaces yet. Add one on the computer.").foregroundStyle(VerdeTheme.muted)
            }
            ForEach(workspaces, id: \.workspace_id) { workspace in
                Toggle(isOn: Binding(get: { selected.contains(workspace.workspace_id) },
                                     set: { on in if on { selected.insert(workspace.workspace_id) } else { selected.remove(workspace.workspace_id) } })) {
                    Text(workspace.label.isEmpty ? workspace.path : workspace.label).lineLimit(1)
                }
            }
        }
    }
}

/// New companion: a live preview, the look carousel (Cubby first and preselected), Cubby's shape,
/// a name with a dice, brain and autonomy. Never asks for scope: a new companion works across all
/// workspaces.
struct CompanionCreateView: View {
    let model: CompanionModel
    let browse: BrowseModel
    /// Shown inside the sheet as the first-run state (no Cancel).
    var firstRun = false
    var done: () -> Void = {}
    @State private var appearance = CompanionAppearance()
    @State private var name = ""
    @State private var autonomy = CompanionAutonomy.steady
    @State private var provider = ""
    @State private var providers: [ChatChoice] = []
    @State private var error: String?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true

    private var cleanName: String { cleanCompanionName(name) }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    CompanionAvatar(appearance: appearance, state: .thinking, width: 110,
                                    label: cleanName.isEmpty ? "Preview" : cleanName, badges: false)
                        .padding(.vertical, 8)
                    Text("\(appearance.look.label)\(appearance.look == .cubby ? " · " + appearance.shape.label : "") · works across all your workspaces")
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
            TitledSection("Pick a look") {
                CompanionLookGrid(appearance: $appearance)
                if appearance.look == .cubby {
                    DisclosureGroup("Shape: \(appearance.shape.label)") { CubbyShapeGrid(appearance: $appearance) }
                        .accessibilityIdentifier("companion-create-shape")
                }
            }
            Section {
                HStack {
                    TextField("Name", text: $name).textInputAutocapitalization(.words).submitLabel(.done)
                        .accessibilityIdentifier("companion-create-name")
                    Button { name = suggestCompanionName(taken: model.list, avoiding: name) } label: {
                        Image(systemName: "dice").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suggest a name")
                }
            } header: { SectionTitle("Name it") } footer: {
                Text("This is the name everyone sees. \(appearance.look.label) is just the costume.")
            }
            Section {
                Picker("Brain", selection: $provider) {
                    Text("Default brain").tag("")
                    ForEach(providers, id: \.id) { choice in Text(choice.label).tag(choice.id) }
                }
            } header: { SectionTitle("Brain") } footer: { Text("Change the model and effort later in Settings › Brain.") }
            TitledSection("How independent?") { CompanionAutonomyPicker(autonomy: $autonomy) }
            if let error {
                Text(error).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
            }
            Section {
                Button {
                    Task { await create() }
                } label: {
                    if working { ProgressView() } else { Text(cleanName.isEmpty ? "Meet your companion" : "Meet \(cleanName)") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(working || cleanName.isEmpty)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("companion-create")
                .listRowBackground(Color.clear)
            }
        }
        .headerProminence(.increased)
        .scrollContentBackground(.hidden)
        .background(VerdeTheme.background)
        .onChange(of: name) { _, value in let clipped = utf8Prefix(value, CompanionRow.nameLimit); if clipped != value { name = clipped } }
        .task {
            if name.isEmpty { name = suggestCompanionName(taken: model.list) }
            await loadProviders()
        }
    }

    /// The host's providers, as New chat offers them.
    private func loadProviders() async {
        guard let home = mostRecentOpenWorkspace(browse.state.workspaces?.items ?? [])?.workspace_id else { return }
        let manage = ManageModel(browse: browse)
        await manage.start()
        await manage.select(home)
        providers = (manage.view?.new_chat.providers ?? []).filter(\.enabled)
    }

    private func create() async {
        error = nil
        working = true
        defer { working = false }
        let draft = CompanionDraft(name: name, appearance: appearance, autonomy: autonomy, provider: provider)
        if let failure = await model.create(draft) { error = failure; return }
        done()
        if !firstRun { dismiss() }
    }
}

/// The create flow as its own sheet (from Settings › Companions).
struct CompanionCreateSheet: View {
    let model: CompanionModel
    let browse: BrowseModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CompanionCreateView(model: model, browse: browse)
                .navigationTitle("New companion")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) } }
        }
        .tint(VerdeTheme.accent)
    }
}

/// The two global companion preferences (Settings › Appearance › Companions).
struct CompanionAppearancePrefsSection: View {
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true
    @AppStorage(CompanionLookPrefs.reduceMotionKey) private var reduceMotion = false

    var body: some View {
        Section {
            Toggle("Match companion colors to theme", isOn: $matchTheme)
                .accessibilityIdentifier("companions-match-theme")
            Toggle("Reduce companion motion", isOn: $reduceMotion)
                .accessibilityIdentifier("companions-reduce-motion")
        } header: { SectionTitle("Companions") } footer: {
            Text("When matching is on, companions set to Auto recolor with your theme; when off they use their Original colors unless you set a color. Reduce motion shows still poses, and also follows Reduce Motion in iOS Accessibility settings.")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
        }
    }
}
