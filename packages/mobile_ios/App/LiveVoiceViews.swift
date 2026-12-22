import SwiftUI

/// State of the discoverable two-way Live voice pill in companion headers (parity with Android).
enum CompanionLiveButtonState: Equatable {
    case ready, connecting, active, offline, unsupported, switching
}

func companionLiveButtonState(phase: LiveVoice.Phase, liveSupported: Bool, online: Bool, isActive: Bool) -> CompanionLiveButtonState {
    switch phase {
    case .live: return .active
    case .connecting: return .connecting
    case .idle, .failed:
        if !liveSupported { return .unsupported }
        if !online { return .offline }
        if !isActive { return .switching }
        return .ready
    }
}

func companionLiveButtonLabel(_ state: CompanionLiveButtonState) -> String {
    switch state {
    case .active: return "End live"
    case .connecting: return "Connecting…"
    case .ready, .offline, .unsupported, .switching: return "Live"
    }
}

func companionLiveButtonDescription(_ state: CompanionLiveButtonState, companionName: String, hostLabel: String?) -> String {
    switch state {
    case .ready: return "Start live voice chat with \(companionName)"
    case .connecting: return "Cancel live voice chat with \(companionName)"
    case .active: return "End live voice chat with \(companionName)"
    case .offline: return "Live voice unavailable: \(hostLabel ?? "host") is offline"
    case .unsupported: return "Live voice unavailable: update verde on \(hostLabel ?? "this host")"
    case .switching: return "Live voice unavailable while opening \(companionName)"
    }
}

/// Discoverable two-way Live voice pill in companion headers, visually and semantically distinct
/// from the composer's dictation microphone. Shows start, connecting, active/end, and disabled
/// unavailable (offline / unsupported) states on phone and larger layouts.
struct CompanionLiveButton: View {
    let state: CompanionLiveButtonState
    let companionName: String
    let hostLabel: String?
    let action: () -> Void

    private var enabled: Bool { state == .ready || state == .connecting || state == .active }
    private var active: Bool { state == .active || state == .connecting }

    var body: some View {
        let label = companionLiveButtonLabel(state)
        let description = companionLiveButtonDescription(state, companionName: companionName, hostLabel: hostLabel)
        let fill: Color = switch state {
        case .active: VerdeTheme.accent
        case .connecting: VerdeTheme.accent.opacity(0.18)
        case .ready: VerdeTheme.alternate
        case .offline, .unsupported, .switching: VerdeTheme.alternate.opacity(0.45)
        }
        let border: Color = active ? VerdeTheme.accent : (enabled ? VerdeTheme.border : VerdeTheme.border.opacity(0.45))
        let textColor: Color = switch state {
        case .active: VerdeTheme.onAccent
        case .connecting: VerdeTheme.accent
        case .ready: VerdeTheme.text
        case .offline, .unsupported, .switching: VerdeTheme.muted
        }
        let iconColor: Color = state == .active ? VerdeTheme.onAccent : (enabled ? VerdeTheme.accent : VerdeTheme.muted)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: state == .active ? "waveform.circle.fill" : "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(iconColor)
                Text(label)
                    .font(VerdeTheme.ui(13, bold: true))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(fill, in: Capsule())
            .overlay(Capsule().stroke(border))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .disabled(!enabled)
        .accessibilityLabel(description)
        .accessibilityIdentifier("companion-live")
    }
}

/// An orb that swells with whoever is talking; with Reduce Motion it only changes brightness.
struct LiveOrb: View {
    let input: Double
    let output: Double
    var size: CGFloat = 64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = max(input, output)
        let still = reduceMotion || AppearanceSettings.shared.reducedMotion
        ZStack {
            Circle().fill(VerdeTheme.accent.opacity(0.18 + 0.3 * level))
                .scaleEffect(still ? 1 : 1 + 0.35 * level)
            Circle().fill(output > input ? VerdeTheme.accent : VerdeTheme.text.opacity(0.85))
                .frame(width: size * 0.55, height: size * 0.55)
                .scaleEffect(still ? 1 : 1 + 0.15 * level)
        }
        .frame(width: size, height: size)
        .animation(still ? nil : .easeOut(duration: 0.12), value: level)
        .accessibilityHidden(true)
    }
}

/// The call bar shown over the whole app during a call (desktop and Grok style): the companion,
/// dots that rise with whoever is talking, then settings, captions, mute and a red end. Tapping the
/// companion, the dots or the captions opens the full view in the Companion sheet.
struct LivePill: View {
    let live: LiveVoice
    let appearance: CompanionAppearance
    let name: String
    @Binding var captionsShown: Bool
    let roomForCaptions: Bool
    let expand: () -> Void
    let openSettings: () -> Void

    private var speaking: Bool { live.phase == .live && live.outputLevel > 0.04 }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button(action: expand) {
                    HStack(spacing: 10) {
                        CompanionAvatar(appearance: appearance, width: 26, badges: false, decorative: true)
                            .frame(width: 40, height: 40)
                            .background(VerdeTheme.accent.opacity(0.19), in: Circle())
                            .overlay(Circle().stroke(speaking ? VerdeTheme.accent : VerdeTheme.border))
                            .accessibilityHidden(true)
                        if live.phase == .connecting {
                            Text("Connecting…").font(VerdeTheme.ui(14))
                                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        } else {
                            LiveDots(live: live, speaking: speaking)
                                .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40)
                        }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liveStatus(live, speaking: speaking, name: name))
                .accessibilityHint("Opens the full Live view.")
                if live.phase == .connecting {
                    Button("Cancel") { live.end() }
                        .font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.danger)
                        .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle()).buttonStyle(.plain)
                        .accessibilityLabel("Cancel live connection")
                } else {
                LivePillButton(systemImage: "gearshape", label: "Voice settings", tone: .plain, action: openSettings)
                LivePillButton(systemImage: "captions.bubble", label: captionsShown ? "Hide captions" : "Show captions",
                               tone: captionsShown ? .selected : .plain) { captionsShown.toggle() }
                LivePillButton(systemImage: live.muted ? "mic.slash.fill" : "mic.fill", label: live.muted ? "Unmute" : "Mute",
                               tone: live.muted ? .warning : .plain) { live.setMuted(!live.muted) }
                    .disabled(live.phase != .live)
                LivePillButton(systemImage: "xmark", label: "End live conversation", tone: .danger) { live.end() }
                }
            }
            .padding(6)
            .background(VerdeTheme.alternate, in: Capsule())
            .overlay(Capsule().stroke(VerdeTheme.border))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            if roomForCaptions && captionsShown && live.phase != .connecting {
                LiveCaptionsCard(live: live, name: name)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: expand)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Opens the full Live view.")
            }
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 12)
    }
}

/// "Listening", "Moss is speaking", "Muted"… for the pill's spoken label.
@MainActor func liveStatus(_ live: LiveVoice, speaking: Bool, name: String) -> String {
    switch live.phase {
    case .connecting: return "Connecting…"
    case .live: return live.muted ? "Muted" : (speaking ? "\(name) is speaking" : "Listening")
    case .failed: return "Live voice stopped"
    case .idle: return "Live voice"
    }
}

private struct LivePillButton: View {
    enum Tone { case plain, selected, warning, danger }
    let systemImage: String
    let label: String
    let tone: Tone
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let colors: (fill: Color, ring: Color, tint: Color) = {
            switch tone {
            case .plain: return (VerdeTheme.panel, VerdeTheme.border, VerdeTheme.muted)
            case .selected: return (VerdeTheme.accent.opacity(0.19), VerdeTheme.accent, VerdeTheme.accent)
            case .warning: return (VerdeTheme.danger.opacity(0.18), VerdeTheme.danger, VerdeTheme.danger)
            case .danger: return (VerdeTheme.danger, VerdeTheme.danger, Color.white)
            }
        }()
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(colors.tint.opacity(enabled ? 1 : 0.4))
                .frame(width: 44, height: 44)
                .background(colors.fill, in: Circle())
                .overlay(Circle().stroke(colors.ring))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A row of dots that rise into a wave with the loudness of whoever is talking; one travelling dot
/// while connecting. With Reduce Motion the wave holds still and only follows the level.
private struct LiveDots: View {
    let live: LiveVoice
    let speaking: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let still = reduceMotion || AppearanceSettings.shared.reducedMotion
        let level = min(max(speaking ? live.outputLevel : (live.muted ? 0 : live.inputLevel), 0), 1)
        let connecting = live.phase == .connecting
        let tint: Color = speaking ? VerdeTheme.accent : (live.phase == .live && !live.muted ? VerdeTheme.muted : VerdeTheme.subtle)
        let accent = VerdeTheme.accent
        let subtle = VerdeTheme.subtle
        TimelineView(.animation(paused: still)) { timeline in
            let phase = still ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 2 * Double.pi
            Canvas { context, size in
                let dot: CGFloat = 4
                let step: CGFloat = 8
                let count = max(Int((size.width + step - dot) / step), 1)
                let span = CGFloat(count) * step - (step - dot)
                let x0 = (size.width - span) / 2
                let mid = size.height / 2
                let travelling = min(Int(phase / (2 * Double.pi) * Double(count)), count - 1)
                for index in 0..<count {
                    let t = count == 1 ? 0.5 : Double(index) / Double(count - 1)
                    let envelope = 1 - abs(t - 0.5) * 1.4
                    let ripple = 0.65 + 0.35 * sin(Double(index) * 1.9 + phase)
                    let height = connecting ? dot : dot + CGFloat(level * envelope * ripple) * size.height * 0.6
                    let color = connecting ? (index == travelling ? accent : subtle) : tint
                    let rect = CGRect(x: x0 + CGFloat(index) * step, y: mid - height / 2, width: dot, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: dot / 2), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Under the pill: what you and the companion are saying right now.
private struct LiveCaptionsCard: View {
    let live: LiveVoice
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if live.userCaption.isEmpty && live.assistantCaption.isEmpty {
                Text(live.phase == .live ? (live.muted ? "Muted. Unmute to talk." : "Listening. Speak naturally.") : liveStatus(live, speaking: false, name: name))
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
            }
            if !live.userCaption.isEmpty {
                Text("You: \(live.userCaption)").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
            }
            if !live.assistantCaption.isEmpty {
                Text("\(name): \(live.assistantCaption)").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.text).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(VerdeTheme.border))
        .accessibilityElement(children: .combine)
    }
}

/// The full Live view in the Companion sheet, opened from the pill: the orb, what you and the companion are saying in
/// big type, provider and voice, Mute and End. The chevron goes back to the pill.
struct LiveVoiceFullView: View {
    let live: LiveVoice
    let name: String
    let collapse: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Button(action: collapse) {
                    Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(VerdeTheme.muted).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Show the conversation")
                Spacer()
            }
            LiveOrb(input: live.inputLevel, output: live.outputLevel, size: 120)
            VStack(spacing: 4) {
                Text(liveStatus(live, speaking: live.phase == .live && live.outputLevel > 0.04, name: name)).font(VerdeTheme.ui(15, bold: true))
                if !live.label.isEmpty { Text(live.label).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted) }
                if let notice = live.notice { Text(notice).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).lineLimit(2) }
            }
            .accessibilityElement(children: .combine)
            ScrollView {
                VStack(spacing: 12) {
                    if !live.userCaption.isEmpty {
                        Text(live.userCaption).font(VerdeTheme.ui(17)).foregroundStyle(VerdeTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .trailing).multilineTextAlignment(.trailing)
                    }
                    if !live.assistantCaption.isEmpty {
                        Text(live.assistantCaption).font(VerdeTheme.ui(22)).foregroundStyle(VerdeTheme.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
                .padding(.horizontal, 4)
            }
            .defaultScrollAnchor(.bottom)
            HStack(spacing: 12) {
                Button { live.setMuted(!live.muted) } label: {
                    Label(live.muted ? "Unmute" : "Mute", systemImage: live.muted ? "mic.slash.fill" : "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(live.phase != .live)
                .accessibilityHint(live.muted ? "Lets your companion hear you again." : "Stops sending your voice.")
                Button(role: .destructive) { live.end() } label: {
                    Label("End", systemImage: "xmark").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PrimaryButtonStyle(fullWidth: false))
                .accessibilityHint("Ends the live conversation.")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VerdeTheme.background)
    }
}

/// Companion settings → Live voice: providers configured on the desktop and their keys.
struct LiveVoiceSettings: View {
    let browse: BrowseModel
    /// Flashes the section when settings open on it for a Live error's repair.
    var highlighted = false

    var body: some View {
        let client = LiveVoiceClient(browse: browse)
        let view = client.view
        Section {
            if let view, view.supported {
                if view.providers.isEmpty {
                    Text(view.loading ? "Loading providers…" : "No live voice providers on this host.").foregroundStyle(VerdeTheme.muted)
                }
                ForEach(view.providers) { provider in
                    NavigationLink {
                        LiveProviderEditor(browse: browse, provider: provider, isDefault: provider.id == view.default_provider)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(provider.label)
                                if provider.id == view.default_provider {
                                    Text("Default").font(VerdeTheme.ui(11, bold: true)).foregroundStyle(VerdeTheme.accent)
                                }
                            }
                            Text(provider.keyDescription).font(VerdeTheme.ui(12))
                                .foregroundStyle(provider.configured ? VerdeTheme.muted : VerdeTheme.warning)
                        }
                    }
                }
            } else if view?.supported == false {
                Text("Update verde on the computer to use live voice.").foregroundStyle(VerdeTheme.muted)
            } else {
                Text("Loading providers…").foregroundStyle(VerdeTheme.muted)
            }
        } header: { SectionTitle("Live voice") } footer: {
            Text("Talk with your companion in real time (double-tap the bubble or use Live in the companion sheet). Uses your own xAI, OpenAI or Google API key, kept on your desktop. ChatGPT, SuperGrok and Gemini app subscriptions don't include API access.")
        }
        .listRowBackground(highlighted ? VerdeTheme.accent.opacity(0.18) : nil)
        .task(id: browse.hostID) { await client.refresh() }
    }
}

struct LiveProviderEditor: View {
    let browse: BrowseModel
    let provider: LiveVoiceProvider
    let isDefault: Bool
    /// Sends the changed fields (provider, key, model, voice, default; nil = unchanged) and returns
    /// an error message. Tests replace it; by default it goes to the desktop.
    var save: ((String, String?, String?, String?, Bool?) async -> String?)?
    @State private var apiKey = ""
    @State private var voice = ""
    @State private var model = ""
    @State private var makeDefault = false
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                SecureField(provider.configured ? "Replace API key" : "API key", text: $apiKey)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("live-api-key")
            } header: { SectionTitle("API key") } footer: {
                Text("\(provider.keyDescription). A new key is sent to your desktop and stored only there; it never stays on this \(localDeviceModel). Subscriptions like ChatGPT, SuperGrok or Gemini don't include API access — create a key in the provider's developer console.")
            }
            if !provider.pickerVoices.isEmpty {
                TitledSection("Voice") {
                    // Menu rows show the name with the short description underneath.
                    Picker("Voice", selection: $voice) {
                        ForEach(provider.pickerVoices) { option in
                            VStack(alignment: .leading) {
                                Text(option.name)
                                if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(.secondary) }
                            }
                            .tag(option.id)
                        }
                    }
                }
            }
            Section {
                TextField("Model", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { SectionTitle("Advanced") } footer: { Text("Leave as is unless you need a specific realtime model.") }
            Section {
                Toggle("Use for live voice by default", isOn: $makeDefault)
            }
            if let message { Text(message).foregroundStyle(message == "Saved." ? VerdeTheme.accent : VerdeTheme.warning) }
            Button {
                Task {
                    saving = true
                    let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fields = (provider.id, key.isEmpty ? nil : key, model == provider.model ? nil : model,
                                  voice == provider.selectedVoiceID ? nil : voice, makeDefault == isDefault ? nil : makeDefault)
                    let error = if let save { await save(fields.0, fields.1, fields.2, fields.3, fields.4) } else {
                        await LiveVoiceClient(browse: browse).configure(provider: fields.0, apiKey: fields.1, model: fields.2,
                                                                        voice: fields.3, makeDefault: fields.4)
                    }
                    apiKey = "" // Never kept on the phone.
                    saving = false
                    message = error ?? "Saved."
                }
            } label: { if saving { ProgressView() } else { Text("Save on desktop") } }
            .disabled(saving)
        }
        // S32 / I14-6: sentence-case headers in sheets too (the root setting stops at a sheet).
        .headerProminence(.increased)
        .scrollContentBackground(.hidden)
        .background(VerdeTheme.background)
        .navigationTitle(provider.label)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            voice = provider.selectedVoiceID ?? provider.pickerVoices.first?.id ?? ""
            model = provider.model
            makeDefault = isDefault
        }
        .onDisappear { apiKey = "" }
    }
}
