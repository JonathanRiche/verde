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

/// Preview caption in the create sheet: appearance summary plus the chosen workspace scope.
func companionCreatePreviewCaption(_ appearance: CompanionAppearance, matchTheme: Bool,
                                   scope: CompanionScope, selectedWorkspaces: Int) -> String {
    let scopeText: String
    switch scope {
    case .all:
        scopeText = "works across all your workspaces"
    case .selected:
        if selectedWorkspaces == 0 {
            scopeText = "pick at least one workspace"
        } else {
            let noun = selectedWorkspaces == 1 ? "workspace" : "workspaces"
            scopeText = "works in \(selectedWorkspaces) selected \(noun)"
        }
    }
    return companionAppearanceCaption(appearance, matchTheme: matchTheme) + " · " + scopeText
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

/// The look `by` places along the picker order, wrapping around.
func companionLookStep(_ look: CompanionLook, by: Int) -> CompanionLook {
    let all = CompanionLook.allCases
    guard let index = all.firstIndex(of: look) else { return .cubby }
    return all[((index + by) % all.count + all.count) % all.count]
}

/// R2.3: the looks as a swipe carousel under the preview (Cubby first). Swiping the row scrolls; a
/// tap picks; VoiceOver swipes up/down and the arrow keys step through the looks.
struct CompanionLookCarousel: View {
    @Binding var appearance: CompanionAppearance
    /// The inset-grouped form's row margin (the section headings and the Shape/Color rows use it).
    static let sideMargin: CGFloat = 20

    private func step(_ by: Int) { appearance.look = companionLookStep(appearance.look, by: by) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CompanionLook.allCases) { look in
                        PickerTile(appearance: CompanionAppearance(look: look, shape: appearance.shape, color: appearance.color),
                                   title: look.label, selected: appearance.look == look, size: 40) { appearance.look = look }
                            .frame(width: 64)
                            .id(look)
                    }
                }
                .padding(.vertical, 2)
                // Content padding (inside the scroll view) equal to the sheet's side margin, so the
                // first and last tiles line up with the section headings instead of sitting flush.
                .padding(.horizontal, CompanionLookCarousel.sideMargin)
            }
            .onChange(of: appearance.look, initial: true) { _, look in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(look, anchor: .center) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Looks")
        .accessibilityValue(appearance.look.label)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("companion-look-carousel")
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

/// The chosen color as one line: "Auto · follows theme", "Original" or the swatch name.
func companionColorChoiceLabel(_ color: CompanionColorChoice, matchTheme: Bool) -> String {
    switch color {
    case .auto: return matchTheme ? "Auto · follows theme" : "Auto · Original (theme matching off)"
    case .original: return "Original"
    case .hex(let value): return companionSwatchName(value) == value ? "Custom \(value)" : companionSwatchName(value)
    }
}

/// Auto, Original, the 12 swatches and Reset.
struct CompanionColorPicker: View {
    @Binding var color: CompanionColorChoice
    let matchTheme: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(companionColorChoiceLabel(color, matchTheme: matchTheme)).font(VerdeTheme.ui(14, bold: true))
                .accessibilityLabel("Color: " + companionColorChoiceLabel(color, matchTheme: matchTheme))
            Text("Auto follows your theme\(matchTheme ? "" : " (theme matching is off in Settings, so Auto uses Original)"). Original keeps Verde's colors.")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 8) {
                swatch(.auto, label: "Auto · follows theme, default") {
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
    /// Preferred initial Home machine id (falls back to active or first eligible home).
    var initialHostID: String? = nil
    /// Called with `(homeHostID, createdCompanionID)` right after creation succeeds.
    var onCreatedHost: ((_ hostID: String, _ companionID: String?) -> Void)? = nil
    var done: () -> Void = {}
    @State private var selectedHostID: String?
    @State private var selectedHostLabel: String?
    @State private var appearance = CompanionAppearance()
    @State private var name = ""
    @State private var autonomy = CompanionAutonomy.steady
    /// R1: always a real harness and a concrete model, never a "default" brain.
    @State private var provider = ""
    @State private var modelID = ""
    /// R3: reasoning effort and speed when the harness and model offer them ("" = the harness default).
    @State private var effort = ""
    @State private var speed = ""
    @State private var manage: ManageModel?
    /// The workspace whose New chat catalog lists harnesses and models.
    @State private var catalogWorkspace: String?
    @State private var catalogLoaded = false
    /// R2.3 "↔ Works across": set on the new companion right after it is created.
    @State private var scope = CompanionScope.all
    @State private var scopeIDs = Set<String>()
    @State private var error: String?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true

    private var cleanName: String { cleanCompanionName(name) }

    /// Actual paired daemons with stable identity and create permission.
    private var createHomes: [CreateCompanionHome] {
        let inputs: [UnifiedCompanionHostInput] = browse.hosts.rows.map { row in
            let pinned = browse.pinned(row.saved.id)
            let session = browse.hosts.session(row.saved.id)
            let compView = decodeCompanionView(session?.store.snapshots["companion"])
            return UnifiedCompanionHostInput(
                hostID: row.saved.id,
                label: row.saved.label,
                host: row.view,
                fatal: row.fatal,
                networkAvailable: pinned.state.networkAvailable,
                view: compView,
                workspaces: pinned.state.workspaces?.items ?? [],
                status: deviceStatus(pinned.state)
            )
        }
        return buildCreateCompanionHomes(hosts: inputs, activeHostID: browse.hosts.active, activeList: model.list)
    }

    private var resolvedHome: CreateCompanionHome? {
        resolveSelectedCreateHome(
            homes: createHomes,
            selectedHostID: selectedHostID,
            selectedHostLabel: selectedHostLabel,
            fallbackHostID: initialHostID ?? browse.hostID
        )
    }

    private var displayedHomes: [CreateCompanionHome] {
        let homes = createHomes
        if let resolvedHome, !homes.contains(where: { $0.hostID == resolvedHome.hostID }) {
            return [resolvedHome] + homes
        }
        return homes
    }

    private var targetList: CompanionList? { resolvedHome?.list ?? model.list }
    private var targetWorkspaces: [Workspace] {
        if let resolvedHome { return resolvedHome.workspaces }
        return browse.state.workspaces?.items ?? []
    }
    private var canCreateOnSelectedHome: Bool { resolvedHome?.canCreate ?? true }

    /// The New chat view for the catalog workspace.
    private var newChat: ManageNewChat? {
        guard let chat = manage?.view?.new_chat, chat.workspace_id == catalogWorkspace else { return nil }
        return chat
    }
    private var providers: [ChatChoice] { (newChat?.providers ?? []).filter(\.enabled) }
    /// The chosen harness's models, from the same catalog the composer uses.
    private var models: [ChatChoice] {
        guard let chat = newChat, chat.selection.provider == provider else { return [] }
        return chat.catalogs.models
    }
    /// The harness's own default model, as its composer would pick it.
    private var harnessDefaultModel: String {
        companionDefaultModel(selection: newChat?.selection.model, models: models, defaultLabel: newChat?.catalogs.default_model_label)
    }
    /// Re-defaults the model when the catalog for the chosen harness arrives or changes.
    private var catalogKey: String { provider + "|" + models.map(\.id).joined(separator: ",") }
    /// The harness's efforts and speeds for the chosen model (the composer's catalog).
    private var efforts: [ChatChoice] { models.isEmpty ? [] : (newChat?.catalogs.efforts ?? []) }
    private var speeds: [ChatChoice] { models.isEmpty ? [] : (newChat?.catalogs.speeds ?? []) }
    /// Re-defaults effort and speed when that catalog changes (a new harness or model).
    private var settingsKey: String {
        [catalogKey, modelID, efforts.map(\.id).joined(separator: ","), speeds.map(\.id).joined(separator: ",")].joined(separator: "|")
    }

    var body: some View {
        Form {
            if let home = resolvedHome {
                Section {
                    if displayedHomes.count <= 1 {
                        HStack {
                            Text(home.label).font(VerdeTheme.ui(15, bold: true))
                            Spacer(minLength: 8)
                            if !home.canCreate {
                                Text("Unavailable").font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.warning)
                            }
                        }
                        .accessibilityIdentifier("companion-create-home-single")
                    } else {
                        Picker("Home machine", selection: Binding(
                            get: { home.hostID },
                            set: { picked in
                                guard picked != selectedHostID else { return }
                                selectedHostID = picked
                                selectedHostLabel = displayedHomes.first(where: { $0.hostID == picked })?.label ?? picked
                                provider = ""
                                modelID = ""
                                effort = ""
                                speed = ""
                                scopeIDs = []
                                error = nil
                            }
                        )) {
                            ForEach(displayedHomes) { item in
                                Text(item.canCreate ? item.label : "\(item.label) (offline)").tag(item.hostID)
                            }
                        }
                        .accessibilityIdentifier("companion-create-home-picker")
                    }
                    if let reason = home.unavailableReason {
                        Text(reason)
                            .font(VerdeTheme.ui(12))
                            .foregroundStyle(VerdeTheme.warning)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("companion-create-home-unavailable")
                    }
                } header: { SectionTitle("Home machine") }
            }
            Section {
                VStack(spacing: 8) {
                    CompanionAvatar(appearance: appearance, state: .thinking, width: 110,
                                    label: cleanName.isEmpty ? "Preview" : cleanName, badges: false)
                        .padding(.vertical, 8)
                        // Swipe the preview to try the next or previous look.
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 24).onEnded { value in
                            if value.translation.width < -24 { appearance.look = companionLookStep(appearance.look, by: 1) }
                            else if value.translation.width > 24 { appearance.look = companionLookStep(appearance.look, by: -1) }
                        })
                    Text(companionCreatePreviewCaption(appearance, matchTheme: matchTheme, scope: scope, selectedWorkspaces: scopeIDs.count))
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
            Section {
                CompanionLookCarousel(appearance: $appearance)
                    // Edge to edge so it scrolls under the margins; the content carries the padding.
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            } header: { SectionTitle("Pick a look") } footer: { Text("Look: \(appearance.look.label) · swipe for more") }
            Section {
                HStack {
                    TextField("Name", text: $name).textInputAutocapitalization(.words).submitLabel(.done)
                        .accessibilityIdentifier("companion-create-name")
                    Button { name = suggestCompanionName(taken: targetList, avoiding: name) } label: {
                        Image(systemName: "dice").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suggest a name")
                }
            } header: { SectionTitle("Name it") } footer: {
                Text("This is the name everyone sees. \(appearance.look.label) is just the costume.")
            }
            Section {
                Menu {
                    Button { scope = .all } label: { scopeOption("All workspaces", on: scope == .all) }
                    Button { scope = .selected } label: { scopeOption("Only selected…", on: scope == .selected) }
                } label: {
                    HStack {
                        Text("↔ Works across: " + (scope == .all ? "All workspaces" : "\(scopeIDs.count) selected"))
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(VerdeTheme.subtle)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Works across, " + (scope == .all ? "All workspaces" : "\(scopeIDs.count) selected workspaces"))
                .accessibilityIdentifier("companion-create-scope")
                if scope == .selected {
                    CompanionScopeEditor(scope: $scope, selected: $scopeIDs,
                                         workspaces: workspacesBesideCompanionRow(targetWorkspaces, rowShown: true))
                }
            } footer: { Text(scope == .all ? "Every workspace, including ones you add later." : "Pick at least one workspace.") }
            if appearance.look == .cubby {
                TitledSection("Shape") {
                    CubbyShapeGrid(appearance: $appearance)
                        .listRowInsets(EdgeInsets(top: 8, leading: CompanionLookCarousel.sideMargin, bottom: 8, trailing: CompanionLookCarousel.sideMargin))
                }
            }
            TitledSection("Color") {
                CompanionColorPicker(color: $appearance.color, matchTheme: matchTheme)
                    .listRowInsets(EdgeInsets(top: 8, leading: CompanionLookCarousel.sideMargin, bottom: 8, trailing: CompanionLookCarousel.sideMargin))
            }
            brainSection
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
                .disabled(working || !canCreateOnSelectedHome || cleanName.isEmpty || provider.isEmpty || modelID.isEmpty || (scope == .selected && scopeIDs.isEmpty))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("companion-create")
                .listRowBackground(Color.clear)
            }
        }
        .headerProminence(.increased)
        .scrollContentBackground(.hidden)
        .background(VerdeTheme.background)
        .onChange(of: name) { _, value in let clipped = utf8Prefix(value, CompanionRow.nameLimit); if clipped != value { name = clipped } }
        .onChange(of: catalogKey) { _, _ in
            if modelID.isEmpty || !models.contains(where: { $0.id == modelID }) { modelID = harnessDefaultModel }
        }
        .onChange(of: settingsKey) { _, _ in
            effort = companionDefaultSetting(selection: newChat?.selection.effort, choices: efforts)
            speed = companionDefaultSetting(selection: newChat?.selection.speed, choices: speeds)
        }
        // A model's efforts and speeds come from New chat with that model selected.
        .onChange(of: modelID) { _, value in
            guard !value.isEmpty, let manage, let home = catalogWorkspace, newChat?.selection.model != value else { return }
            Task { await manage.select(home, ChatSelection(provider: provider, model: value)) }
        }
        .task(id: resolvedHome?.hostID ?? browse.hostID ?? "") {
            if selectedHostID == nil, let home = resolvedHome {
                selectedHostID = home.hostID
                selectedHostLabel = home.label
            } else if let home = resolvedHome, home.hostID == selectedHostID, !home.label.isEmpty {
                selectedHostLabel = home.label
            }
            if name.isEmpty { name = suggestCompanionName(taken: targetList) }
            await loadCatalog(forHost: resolvedHome?.hostID ?? browse.hostID)
        }
    }

    /// Harness, then that harness's models. No "default" entries: R1.
    @ViewBuilder private var brainSection: some View {
        Section {
            if providers.isEmpty {
                if catalogLoaded && catalogWorkspace == nil {
                    Text("Add a workspace on the computer to choose your companion's brain.").foregroundStyle(VerdeTheme.muted)
                } else {
                    ProgressView("Loading harnesses…")
                }
            } else {
                Picker("Harness", selection: Binding(get: { provider }, set: { id in Task { await pickProvider(id) } })) {
                    ForEach(providers, id: \.id) { choice in Text(choice.label).tag(choice.id) }
                }
                .accessibilityIdentifier("companion-create-harness")
                let real = models.filter { !isDefaultChoice($0.id) }
                if real.isEmpty && models.isEmpty {
                    ProgressView("Loading models…")
                } else {
                    Picker("Model", selection: $modelID) {
                        ForEach(real.isEmpty ? models : real, id: \.id) { choice in
                            Text(choice.label + (choice.favorite ? " ★" : "")).tag(choice.id)
                        }
                    }
                    .accessibilityIdentifier("companion-create-model")
                    if !efforts.isEmpty {
                        Picker("Effort", selection: $effort) {
                            ForEach(efforts, id: \.id) { choice in Text(choice.label).tag(isDefaultChoice(choice.id) ? "" : choice.id) }
                        }
                        .accessibilityIdentifier("companion-create-effort")
                    }
                    if speeds.count > 1 {
                        Picker("Speed", selection: $speed) {
                            ForEach(speeds, id: \.id) { choice in Text(composerSpeedLabel(choice.id)).tag(isDefaultChoice(choice.id) ? "" : choice.id) }
                        }
                        .accessibilityIdentifier("companion-create-speed")
                    }
                }
            }
        } header: { SectionTitle("Brain") } footer: { Text("Change the brain later from the composer's model chip or Settings › Brain.") }
    }

    private func scopeOption(_ title: String, on: Bool) -> some View {
        if on { return AnyView(Label(title, systemImage: "checkmark")) }
        return AnyView(Text(title))
    }

    /// The selected Home machine's harnesses as New chat offers them, preselecting its default (else Claude).
    private func loadCatalog(forHost hostID: String?) async {
        catalogLoaded = false
        catalogWorkspace = nil
        manage = nil
        defer { catalogLoaded = true }
        let targetBrowse = hostID.map { browse.pinned($0) } ?? browse
        let workspaces = targetBrowse.state.workspaces?.items ?? targetWorkspaces
        guard let home = mostRecentOpenWorkspace(workspaces)?.workspace_id else { return }
        let next = ManageModel(browse: targetBrowse)
        await next.start()
        manage = next
        catalogWorkspace = home
        await next.select(home)
        let chosen = companionDefaultProvider(current: newChat?.selection.provider, providers: providers)
        guard !chosen.isEmpty else { return }
        await pickProvider(chosen)
    }

    /// A new harness re-defaults the model to that harness's default.
    private func pickProvider(_ id: String) async {
        guard let manage, let home = catalogWorkspace else { return }
        provider = id
        modelID = ""
        if newChat?.selection.provider != id { await manage.select(home, ChatSelection(provider: id)) }
        if provider == id { modelID = harnessDefaultModel }
    }

    private func create() async {
        error = nil
        if let home = resolvedHome, !home.canCreate {
            error = home.unavailableReason ?? "The selected home machine is unavailable."
            return
        }
        working = true
        defer { working = false }
        let draft = CompanionDraft(name: name, appearance: appearance, autonomy: autonomy, provider: provider, model: modelID,
                                   effort: effort, speed: speed)
        if let targetHost = resolvedHome?.hostID {
            let outcome = await model.create(draft, onHost: targetHost, scope: scope, scopeWorkspaceIDs: scopeIDs.sorted())
            if let failure = outcome.error {
                error = failure
                if firstRun, failure == companionScopeNotSet { model.scopeWarning = companionScopeWarning(draft.name) }
                return
            }
            if let onCreatedHost {
                onCreatedHost(targetHost, outcome.id)
            }
            done()
            if !firstRun { dismiss() }
            return
        }
        if let failure = await model.create(draft) { error = failure; return }
        // Create never sends a scope; "Only selected…" is set on the new companion right away.
        if scope == .selected {
            var patch = CompanionPatch()
            patch.scope = .selected
            patch.scope_workspace_ids = scopeIDs.sorted()
            guard let id = model.active?.id, await model.update(id, patch) == nil else {
                error = companionScopeNotSet
                if firstRun { model.scopeWarning = companionScopeWarning(draft.name) }
                return
            }
        }
        done()
        if !firstRun { dismiss() }
    }
}

/// The create flow as its own sheet (from Settings › Companions).
struct CompanionCreateSheet: View {
    let model: CompanionModel
    let browse: BrowseModel
    var initialHostID: String? = nil
    var onCreatedHost: ((_ hostID: String, _ companionID: String?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CompanionCreateView(model: model, browse: browse, initialHostID: initialHostID, onCreatedHost: onCreatedHost)
                .navigationTitle("New companion")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) } }
        }
        .tint(VerdeTheme.accent)
    }
}

/// The two global companion preferences (Settings › Appearance › Companions).
struct CompanionAppearancePrefsSection: View {
    @AppStorage(CompanionLookPrefs.showEntryPointsKey) private var showShortcuts = CompanionLookPrefs.showEntryPointsDefault
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true
    @AppStorage(CompanionLookPrefs.reduceMotionKey) private var reduceMotion = false
    @AppStorage(CompanionLookPrefs.headerScopeKey) private var headerScope = false

    var body: some View {
        Section {
            Toggle("Show Companions shortcuts", isOn: $showShortcuts)
                .accessibilityIdentifier("companions-show-shortcuts")
            Toggle("Match companion colors to theme", isOn: $matchTheme)
                .accessibilityIdentifier("companions-match-theme")
            Toggle("Reduce companion motion", isOn: $reduceMotion)
                .accessibilityIdentifier("companions-reduce-motion")
            Toggle("Show workspace scope in companion header", isOn: $headerScope)
                .accessibilityIdentifier("companions-header-scope")
        } header: { SectionTitle("Companions") } footer: {
            Text("Shortcuts are the Companions tab and the create card on Home; the Companions row in the drawer and the bubble stay either way. When matching is on, companions set to Auto recolor with your theme; when off they use their Original colors unless you set a color. Reduce motion shows still poses, and also follows Reduce Motion in iOS Accessibility settings. “Works across” is always in a companion's ⋯ menu; the header setting also shows it as a pill.")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
        }
    }
}
