import SwiftUI

/*
 * Layout by the width the root view actually has, never by device model, so a foldable, an iPad
 * window and a rotated phone all follow the same rules. The math is pure and unit tested; RootView
 * places the panes with it. The panes sit in one ZStack and move by padding and offset, so the
 * navigation stack and an open chat keep their identity (draft, scroll position) across thresholds.
 */

enum AdaptiveTier: Equatable {
    /// Under 600: one stack (the chat list, then what it opens), companion and menus as sheets.
    case phone
    /// 600–699: still one stack, with capped transcript text and the one-row composer controls.
    case single
    /// 700–999: the chat list column beside the content; the companion is a sheet.
    case split
    /// 1000 and up: list, content and, only while it is open, the companion in a third pane.
    case triple

    /// The same window-width breakpoints as Android's AdaptiveLayout (600/700/1000).
    static let singleMinWidth: CGFloat = 600
    static let splitMinWidth: CGFloat = 700
    static let tripleMinWidth: CGFloat = 1000

    init(width: CGFloat) {
        if width >= Self.tripleMinWidth { self = .triple }
        else if width >= Self.splitMinWidth { self = .split }
        else if width >= Self.singleMinWidth { self = .single }
        else { self = .phone }
    }

    /// Capped transcript text and the one-row composer controls.
    var wide: Bool { self != .phone }
    /// The chat list is a permanent column beside the content.
    var docked: Bool { self == .split || self == .triple }
    /// The companion opens as a third pane rather than a sheet.
    var companionPane: Bool { self == .triple }
}

/// The list column's width for a text size (I11-2): 300 points, growing to 380 at the accessibility
/// sizes so titles keep their words; never more than ~46% of the window.
func adaptiveSidebarWidth(_ size: DynamicTypeSize, window: CGFloat) -> CGFloat {
    let wanted: CGFloat
    switch size {
    case ...DynamicTypeSize.large: wanted = 300
    case .xLarge: wanted = 310
    case .xxLarge: wanted = 320
    case .xxxLarge: wanted = 340
    case .accessibility1: wanted = 360
    default: wanted = 380
    }
    return max(AdaptivePanes.sidebarWidth, min(wanted, (window * 0.46).rounded()))
}

/// Where each pane goes for a width and the user's choices. One rule per tier, with no in-between
/// states: under 1000 the companion is always a sheet; from 1000 it is a third pane beside the list
/// and the content, narrowed (never below `mossMinWidth`) so the content keeps `contentMinWidth`.
/// 300 + 320 + 360 = 980 fits the 1000 breakpoint, so the list never hides for the companion.
struct AdaptivePanes: Equatable {
    static let sidebarWidth: CGFloat = 300
    static let mossPaneWidth: CGFloat = 320
    static let mossMinWidth: CGFloat = 280
    static let contentMinWidth: CGFloat = 360

    let tier: AdaptiveTier
    /// The chat list column is on screen beside the content.
    let showsChats: Bool
    /// The companion is open as the third pane.
    let mossVisible: Bool
    /// The list column's width at this text size.
    let sidebar: CGFloat
    let mossWidth: CGFloat
    let mossLeading: CGFloat
    let contentLeading: CGFloat
    let contentTrailing: CGFloat

    /// - Parameters:
    ///   - sidebarCollapsed: the user hid the list column for a full-width diff or terminal.
    ///   - mossOpen: the user opened the companion; nothing else may set this.
    init(width: CGFloat, sidebarCollapsed: Bool, mossOpen: Bool, sidebarWidth: CGFloat = AdaptivePanes.sidebarWidth,
         mossPaneWidth: CGFloat = AdaptivePanes.mossPaneWidth) {
        let tier = AdaptiveTier(width: width)
        let list = tier.docked && !sidebarCollapsed
        let moss = tier.companionPane && mossOpen
        let listWidth: CGFloat = list ? sidebarWidth : 0
        let room = width - listWidth - Self.contentMinWidth
        let pane: CGFloat = moss ? max(Self.mossMinWidth, min(mossPaneWidth, room)) : 0
        self.tier = tier
        sidebar = sidebarWidth
        showsChats = list
        mossVisible = moss
        mossWidth = pane
        mossLeading = moss ? max(0, width - pane) : 0
        contentLeading = listWidth
        contentTrailing = pane
    }
}

/// A route opened from the list column replaces the content beside it, since the list is the way
/// back; on one stack (under 700) it pushes so Back returns to where the user was.
func adaptivePath<Route: Equatable>(_ path: [Route], opening route: Route, docked: Bool) -> [Route] {
    docked ? [route] : path + [route]
}

/// About 720: long lines are hard to read. Nil leaves a row the full width.
let transcriptTextWidth: CGFloat = 720

/// Wide windows keep the transcript in one centred column (S17): every row, tool calls included
/// (their output scrolls sideways), is capped; only diff cards may use the full width.
func transcriptRowCap(_ item: TranscriptItem, tier: AdaptiveTier) -> CGFloat? {
    guard tier.wide else { return nil }
    switch item {
    case .diff: return nil
    default: return transcriptTextWidth
    }
}

/// The side margin that keeps a list's rows in the centred 720-point column (I11-13); nil (the
/// list's own margins) when the window is no wider than that.
func readableListMargin(_ width: CGFloat) -> CGFloat? {
    let margin = ((width - transcriptTextWidth) / 2).rounded()
    return margin > 16 ? margin : nil
}

/// Lists on wide windows read like the transcript: one centred column, not edge to edge.
struct ReadableListWidth: ViewModifier {
    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content.contentMargins(.horizontal, readableListMargin(geometry.size.width), for: .scrollContent)
        }
    }
}

/// What screens below the root need to know about the current layout.
struct AdaptiveContext: Equatable {
    var tier: AdaptiveTier = .phone
    /// The chat list column is on screen beside the content.
    var slotVisible = false
    /// The content pane's width (0 when unknown); bars move actions into "⋯" when it is narrow.
    var contentWidth: CGFloat = 0
    /// Git actions live in the chat's “⋯” menu at every width.
    var inlineGit: Bool { false }
}

/// I12-7: the chat bar keeps the Commit button only where the title still has room.
let inlineGitMinWidth: CGFloat = 640

private struct AdaptiveContextKey: EnvironmentKey { static let defaultValue = AdaptiveContext() }

extension EnvironmentValues {
    var adaptive: AdaptiveContext {
        get { self[AdaptiveContextKey.self] }
        set { self[AdaptiveContextKey.self] = newValue }
    }
}

extension View {
    /// Out of sight, touch, keyboard focus and VoiceOver, but still mounted so its state survives.
    func adaptivePaneHidden(_ hidden: Bool) -> some View {
        opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).disabled(hidden).accessibilityHidden(hidden)
    }
}

/// The companion as the third pane (1000 points and up): its usual screen under a strip with the
/// way out. Under 1000 the same screen opens as a sheet instead.
struct CompanionPane<Content: View>: View {
    let name: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .hoverEffect()
                    .accessibilityLabel("Close \(name)")
                    .accessibilityIdentifier("companion-pane-close")
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 4)
            Divider().overlay(VerdeTheme.border)
            content()
        }
        .background(VerdeTheme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-pane")
    }
}
