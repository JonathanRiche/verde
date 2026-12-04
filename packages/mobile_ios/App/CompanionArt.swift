import SwiftUI
import UIKit

/*
 * The app side of the companion art (the shared renderer is Shared/CompanionArtCore.swift): the
 * theme palette from the active Verde theme, the state overlays and the animated `CompanionAvatar`.
 */

extension CompanionPalette {
    /// The active Verde theme for `scheme`.
    static func theme(_ scheme: ColorScheme) -> CompanionPalette {
        // The accent-tinted border role (desktop `border`), not the hairline the chrome uses.
        let border = AppearanceSettings.shared.color("border", fallback: 0x375846, light: 0xa6d4b8)
        return poles(background: ArtColor(VerdeTheme.background, scheme: scheme), text: ArtColor(VerdeTheme.text, scheme: scheme),
                     panelMuted: ArtColor(VerdeTheme.mutedPanel, scheme: scheme), border: ArtColor(border, scheme: scheme),
                     accent: ArtColor(VerdeTheme.accent, scheme: scheme), warning: ArtColor(VerdeTheme.warning, scheme: scheme),
                     danger: ArtColor(VerdeTheme.danger, scheme: scheme))
    }
}

/// The badge, ping ring and thought dots around the figure (mockup.css `.bdg`, `.st-waiting`, `.thought`).
private func drawCompanionOverlays(_ context: GraphicsContext, frame: CGRect, state: CompanionAvatarState, palette: CompanionPalette,
                                   backdrop: Color, time: Double, still: Bool) {
    let size = frame.width
    if state == .waiting {
        let p = still ? 0.4 : (time / 1.6).truncatingRemainder(dividingBy: 1)
        let eased = ArtEasing.easeOut.apply(p)
        let scale = 0.9 + 0.35 * eased
        let radius = (size / 2 + 5) * scale
        let ring = Path(ellipseIn: CGRect(x: frame.midX - radius, y: frame.midY - radius, width: radius * 2, height: radius * 2))
        var ctx = context
        ctx.opacity = 0.7 * (0.8 - 0.8 * eased) / 0.8
        ctx.stroke(ring, with: .color(palette.warning.color), lineWidth: 2)
    }
    if state == .thinking {
        for index in 0..<3 {
            let p = ((time - Double(index) * 0.2) / 1.2).truncatingRemainder(dividingBy: 1)
            let wave = p < 0 ? p + 1 : p
            let opacity = still ? 1 : 0.2 + 0.8 * (1 - abs(wave * 2 - 1))
            let x = frame.maxX + 6 - 4 - Double(2 - index) * 6
            let dot = Path(ellipseIn: CGRect(x: x, y: frame.minY - 4, width: 4, height: 4))
            context.fill(dot, with: .color(VerdeTheme.muted.opacity(opacity)))
        }
    }
    let badge: (String, ArtColor)?
    switch state {
    case .blocked: badge = ("!", palette.danger)
    case .done: badge = ("✓", palette.accent)
    case .waiting: badge = ("•", palette.warning)
    default: badge = nil
    }
    if let badge {
        let (glyph, color) = badge
        let d = max(size * 0.36, 12)
        let rect = CGRect(x: frame.maxX + 3 - d, y: frame.maxY + 2 - d, width: d, height: d)
        context.fill(Path(ellipseIn: rect.insetBy(dx: -2, dy: -2)), with: .color(backdrop))
        context.fill(Path(ellipseIn: rect), with: .color(color.color))
        let text = Text(glyph).font(.system(size: max(size * 0.22, 8), weight: .heavy)).foregroundStyle(Color(red: 0x11 / 255, green: 0x11 / 255, blue: 0x11 / 255))
        context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
    }
}

// MARK: - Avatar view

/// One companion drawn `width` points square, with its state's motion and badge. Theme poles flip on
/// light appearances; `color` and the global "match theme" preference pick the palette.
struct CompanionAvatar: View {
    let appearance: CompanionAppearance
    var state: CompanionAvatarState = .idle
    var width: CGFloat = 46
    /// Spoken name; defaults to "<Look> look".
    var label: String?
    /// The corner badge, ping ring and thought dots (lists and pickers; chrome that has its own counts turns them off).
    var badges = true
    /// A named control/header already owns these semantics; don't create a second node.
    var decorative = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true
    @AppStorage(CompanionLookPrefs.reduceMotionKey) private var reduceMotionPref = false

    init(appearance: CompanionAppearance, state: CompanionAvatarState = .idle, width: CGFloat = 46, label: String? = nil,
         badges: Bool = true, decorative: Bool = false) {
        self.appearance = appearance
        self.state = state
        self.width = width
        self.label = label
        self.badges = badges
        self.decorative = decorative
    }

    init(entry: CompanionRow, state: CompanionAvatarState = .idle, width: CGFloat = 46, badges: Bool = true, decorative: Bool = false) {
        self.init(appearance: entry.appearance, state: state, width: width, label: entry.name, badges: badges, decorative: decorative)
    }

    /// Room around the box for overhanging art, the ping ring, dots and badge.
    private static let margin: CGFloat = 0.3

    @ViewBuilder var body: some View {
        if decorative { artwork.accessibilityHidden(true) }
        else {
            artwork.accessibilityElement()
                .accessibilityLabel(label ?? "\(appearance.look.label) look")
                .accessibilityValue(state.label)
        }
    }

    private var still: Bool {
        companionMotionStill(state: state, reduceMotion: systemReduceMotion || reduceMotionPref || AppearanceSettings.shared.reducedMotion)
    }

    private var artwork: some View {
        let palette = companionPalette(theme: .theme(scheme), look: appearance.look, color: appearance.color, matchTheme: matchTheme)
        let nodes = companionArt(appearance, pose: state.pose, palette: palette)
        let full = width * (1 + 2 * Self.margin)
        let look = appearance.look, state = state, still = still, badges = badges
        let backdrop = VerdeTheme.background
        return TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, _ in
                let inset = width * Self.margin
                let frame = CGRect(x: inset, y: inset, width: width, height: width)
                var figure = context
                // Whole-figure motion about (50%, 96%) of the box, like `svg.lk{transform-origin:50% 96%}`.
                if !still, let motion = companionFigureMotion(look, state) {
                    let v = motion.value(at: time)
                    let ox = frame.midX, oy = frame.minY + width * 0.96
                    figure.translateBy(x: ox + v.tx * width, y: oy + v.ty * width)
                    figure.rotate(by: .degrees(v.rot))
                    figure.scaleBy(x: v.sx, y: v.sy)
                    figure.translateBy(x: -ox, y: -oy)
                }
                // viewBox → box, xMidYMid meet.
                let vb = look.viewBox
                let scale = min(width / vb.w, width / vb.h)
                figure.translateBy(x: frame.minX + (width - vb.w * scale) / 2 - vb.x * scale,
                                   y: frame.minY + (width - vb.h * scale) / 2 - vb.y * scale)
                figure.scaleBy(x: scale, y: scale)
                renderCompanionArt(nodes, in: figure, state: state, time: time, still: still)
                if badges {
                    drawCompanionOverlays(context, frame: frame, state: state, palette: palette, backdrop: backdrop, time: time, still: still)
                }
            }
            .frame(width: full, height: full)
        }
        .frame(width: width, height: width)
        .id(scheme) // Theme colors are resolved when drawing; redraw on appearance change.
    }
}
