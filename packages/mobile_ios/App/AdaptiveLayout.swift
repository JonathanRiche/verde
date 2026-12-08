import SwiftUI

/*
 * Layout by the width the root view actually has, never by device model, so a foldable, an iPad
 * window and a rotated phone all follow the same rules. The math is pure and unit tested; RootView
 * places the panes with it. The panes sit in one ZStack and move by padding and offset, so the
 * navigation stack and an open chat keep their identity (draft, scroll position) across thresholds.
 */

enum AdaptiveTier: Equatable {
    /// Under 600: one stack (the chat list, then what it opens, the companion included).
    case phone
    /// 600–699: still one stack, with capped transcript text and the one-row composer controls.
    case single
    /// 700–999: the chat list column beside the content (a chat or the companion).
    case split
    /// 1000 and up: as `split`, with room for wider content.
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

/// Where each pane goes for a width and the user's choices: from 700 the list column sits beside
/// the content unless the user hid it. The companion is content (a stack destination), so it never
/// takes a pane of its own or reserves space.
struct AdaptivePanes: Equatable {
    static let sidebarWidth: CGFloat = 300

    let tier: AdaptiveTier
    /// The chat list column is on screen beside the content.
    let showsChats: Bool
    /// The list column's width at this text size.
    let sidebar: CGFloat
    let contentLeading: CGFloat

    /// - Parameters:
    ///   - sidebarCollapsed: the user hid the list column for a full-width diff or terminal.
    init(width: CGFloat, sidebarCollapsed: Bool, sidebarWidth: CGFloat = AdaptivePanes.sidebarWidth) {
        let tier = AdaptiveTier(width: width)
        let list = tier.docked && !sidebarCollapsed
        self.tier = tier
        sidebar = sidebarWidth
        showsChats = list
        contentLeading = list ? sidebarWidth : 0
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
