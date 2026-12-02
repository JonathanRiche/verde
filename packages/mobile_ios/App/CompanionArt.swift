import SwiftUI
import UIKit

/*
 * Companion looks v2, ported from the canonical mockup art (`mockups/companion-looks.js`, contract
 * §6). Each look is drawn by `CompanionLooks.swift` into a small display list in its SVG viewBox
 * units, with the same shapes, colors (CSS `color-mix` in sRGB) and animated parts as the mockup;
 * this file holds the colors, the theme poles (`mockups/themes.js`), the path parser, the renderer,
 * the per-look motion table and the `CompanionAvatar` view.
 */

// MARK: - Colors

/// sRGB components (0...1) with straight alpha, mixed like CSS `color-mix(in srgb, …)`.
struct ArtColor: Hashable {
    var r: Double, g: Double, b: Double, a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    init(hex: UInt32) {
        self.init(r: Double((hex >> 16) & 255) / 255, g: Double((hex >> 8) & 255) / 255, b: Double(hex & 255) / 255)
    }
    /// `#rrggbb` (any case); nil otherwise.
    init?(hexString: String) {
        guard hexString.count == 7, hexString.first == "#", let value = UInt32(hexString.dropFirst(), radix: 16) else { return nil }
        self.init(hex: value)
    }
    /// A theme color resolved for `scheme` (dynamic System colors differ per appearance).
    init(_ color: Color, scheme: ColorScheme) {
        let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 1
        UIColor(color).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        self.init(r: Double(red), g: Double(green), b: Double(blue), a: Double(alpha))
    }

    static let white = ArtColor(hex: 0xffffff)
    static let black = ArtColor(hex: 0x000000)

    /// Relative luma on the encoded values, as `themes.js` computes it.
    var luma: Double { r * 0.2126 + g * 0.7152 + b * 0.0722 }
    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }

    /// `color-mix(in srgb, self (1-t), other t)`: premultiplied, so a transparent side keeps the other's hue.
    func mix(_ other: ArtColor, _ t: Double) -> ArtColor {
        let t = min(max(t, 0), 1)
        let alpha = a * (1 - t) + other.a * t
        guard alpha > 0 else { return ArtColor(r: 0, g: 0, b: 0, a: 0) }
        func channel(_ x: Double, _ y: Double) -> Double { (x * a * (1 - t) + y * other.a * t) / alpha }
        return ArtColor(r: channel(r, other.r), g: channel(g, other.g), b: channel(b, other.b), a: alpha)
    }
    /// `color-mix(in srgb, self percent%, transparent)`.
    func alpha(_ percent: Double) -> ArtColor { ArtColor(r: r, g: g, b: b, a: a * percent / 100) }
}

/// The colors a look paints from: the four poles plus accent, warning and danger (contract §6).
struct CompanionPalette: Hashable {
    var dark: ArtColor, light: ArtColor, muted: ArtColor, border: ArtColor
    var accent: ArtColor, warning: ArtColor, danger: ArtColor

    /// `ORIGINAL` in companion-looks.js: Verde Legacy, pinned whatever the theme.
    static let original = CompanionPalette(dark: ArtColor(hex: 0x0d1213), light: ArtColor(hex: 0xf0f0f5), muted: ArtColor(hex: 0x38393e),
                                           border: ArtColor(hex: 0x375846), accent: ArtColor(hex: 0x50c878),
                                           warning: ArtColor(hex: 0xfbbf24), danger: ArtColor(hex: 0xff6464))

    /// The poles from theme roles, as `themes.js` `apply()` derives them: dark themes use
    /// bg/text/panel-muted/border; light themes flip so cream stays cream and eyes stay dark.
    static func poles(background: ArtColor, text: ArtColor, panelMuted: ArtColor, border: ArtColor,
                      accent: ArtColor, warning: ArtColor, danger: ArtColor) -> CompanionPalette {
        let light = background.luma >= 0.5
        if !light {
            return CompanionPalette(dark: background, light: text, muted: panelMuted, border: border, accent: accent, warning: warning, danger: danger)
        }
        return CompanionPalette(dark: text.mix(.black, 0.25), light: .white, muted: text.mix(background, 0.55),
                                border: accent.mix(text, 0.5), accent: accent, warning: warning, danger: danger)
    }

    /// The active Verde theme for `scheme`.
    static func theme(_ scheme: ColorScheme) -> CompanionPalette {
        // The accent-tinted border role (desktop `border`), not the hairline the chrome uses.
        let border = AppearanceSettings.shared.color("border", fallback: 0x375846, light: 0xa6d4b8)
        return poles(background: ArtColor(VerdeTheme.background, scheme: scheme), text: ArtColor(VerdeTheme.text, scheme: scheme),
                     panelMuted: ArtColor(VerdeTheme.mutedPanel, scheme: scheme), border: ArtColor(border, scheme: scheme),
                     accent: ArtColor(VerdeTheme.accent, scheme: scheme), warning: ArtColor(VerdeTheme.warning, scheme: scheme),
                     danger: ArtColor(VerdeTheme.danger, scheme: scheme))
    }

    /// This palette with `look`'s key role set to `key`.
    func pinning(_ look: CompanionLook, to key: ArtColor) -> CompanionPalette {
        var out = self
        switch look.keyRole {
        case .accent: out.accent = key
        case .warning: out.warning = key
        case .danger: out.danger = key
        }
        return out
    }
}

/// The palette one avatar renders with: `auto` follows `theme` (or uses `original` when theme
/// matching is off), `original` pins Verde Legacy, a hex pins the look's key color on the theme.
func companionPalette(theme: CompanionPalette, look: CompanionLook, color: CompanionColorChoice, matchTheme: Bool) -> CompanionPalette {
    switch color.effective(matchTheme: matchTheme) {
    case .auto: return theme
    case .original: return .original
    case .hex(let value):
        guard let key = ArtColor(hexString: value) else { return theme }
        return theme.pinning(look, to: key)
    }
}

// MARK: - SVG path data

/// Parses SVG path data (M L H V Q C Z, absolute and relative) in viewBox units.
func svgPath(_ d: String) -> Path {
    enum Token { case command(Character), number(Double) }
    var tokens: [Token] = []
    let chars = Array(d.unicodeScalars)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if CharacterSet.letters.contains(c), c != "e", c != "E" { tokens.append(.command(Character(c))); i += 1; continue }
        if c == " " || c == "," || c == "\n" || c == "\t" { i += 1; continue }
        var j = i
        if chars[j] == "-" || chars[j] == "+" { j += 1 }
        var seenDot = false
        while j < chars.count, CharacterSet.decimalDigits.contains(chars[j]) || (chars[j] == "." && !seenDot) {
            if chars[j] == "." { seenDot = true }
            j += 1
        }
        if j < chars.count, chars[j] == "e" || chars[j] == "E" {
            j += 1
            if j < chars.count, chars[j] == "-" || chars[j] == "+" { j += 1 }
            while j < chars.count, CharacterSet.decimalDigits.contains(chars[j]) { j += 1 }
        }
        if j == i { i += 1; continue }
        var text = ""
        text.unicodeScalars.append(contentsOf: chars[i..<j])
        tokens.append(.number(Double(text) ?? 0))
        i = j
    }

    var path = Path()
    var current = CGPoint.zero, start = CGPoint.zero
    var command: Character = "M"
    var index = 0
    func number() -> Double? {
        guard index < tokens.count, case .number(let value) = tokens[index] else { return nil }
        index += 1
        return value
    }
    func point(_ relative: Bool) -> CGPoint? {
        guard let x = number(), let y = number() else { return nil }
        return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
    }
    while index < tokens.count {
        if case .command(let c) = tokens[index] { command = c; index += 1 }
        let relative = command.isLowercase
        switch command.uppercased() {
        case "M":
            guard let p = point(relative) else { index += 1; continue }
            path.move(to: p); current = p; start = p
            command = relative ? "l" : "L"
        case "L":
            guard let p = point(relative) else { index += 1; continue }
            path.addLine(to: p); current = p
        case "H":
            guard let x = number() else { index += 1; continue }
            current = CGPoint(x: relative ? current.x + x : x, y: current.y); path.addLine(to: current)
        case "V":
            guard let y = number() else { index += 1; continue }
            current = CGPoint(x: current.x, y: relative ? current.y + y : y); path.addLine(to: current)
        case "Q":
            guard let c1 = point(relative), let p = point(relative) else { index += 1; continue }
            path.addQuadCurve(to: p, control: c1); current = p
        case "C":
            guard let c1 = point(relative), let c2 = point(relative), let p = point(relative) else { index += 1; continue }
            path.addCurve(to: p, control1: c1, control2: c2); current = p
        case "Z":
            path.closeSubpath(); current = start
            if index < tokens.count, case .number = tokens[index] { index += 1 }
        default:
            index += 1
        }
    }
    return path
}

// MARK: - Display list

/// Animated parts of a look (the mockup's CSS classes).
enum ArtPart: Equatable { case wag, flapL, flapR, toolL, toolR, sproutLeaves, cubbyHover, cubbyWave, mossGlow, bloomPetals }

struct ArtShape {
    var path: Path
    var fill: ArtColor?
    var stroke: ArtColor?
    var width: Double = 1
    /// Round caps and joins (paths and polygons); ellipses and boxes use the SVG defaults.
    var round = false
    /// `cubbyFlow`: a dashed glow that only shows (and runs) while working.
    var flow = false
}

indirect enum ArtNode {
    case shape(ArtShape)
    /// A transform from its attribute, an optional animated part and that part's transform origin.
    case group(CGAffineTransform, ArtPart?, CGPoint, [ArtNode])
}

/// SVG `rotate(deg cx cy)`.
func artRotate(_ degrees: Double, _ cx: Double, _ cy: Double) -> CGAffineTransform {
    guard degrees != 0 else { return .identity }
    return CGAffineTransform(translationX: cx, y: cy).rotated(by: degrees * .pi / 180).translatedBy(x: -cx, y: -cy)
}

/// Builds a look's display list. Method names follow the mockup's helpers (`ell`, `box`, `path`…).
final class ArtBuilder {
    let pal: CompanionPalette
    private var stack: [[ArtNode]] = [[]]
    init(_ palette: CompanionPalette) { pal = palette }
    var nodes: [ArtNode] { stack[0] }

    private func add(_ node: ArtNode) { stack[stack.count - 1].append(node) }

    func group(_ transform: CGAffineTransform = .identity, part: ArtPart? = nil, origin: (Double, Double) = (0, 0), _ body: () -> Void) {
        stack.append([])
        body()
        let children = stack.removeLast()
        add(.group(transform, part, CGPoint(x: origin.0, y: origin.1), children))
    }

    func ell(_ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ f: ArtColor?, _ s: ArtColor? = nil) {
        add(.shape(ArtShape(path: Path(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)), fill: f, stroke: s)))
    }

    func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ f: ArtColor?, _ s: ArtColor? = nil) {
        let radius = min(r, w / 2, h / 2)
        add(.shape(ArtShape(path: Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: radius, style: .circular), fill: f, stroke: s)))
    }

    func path(_ d: String, _ f: ArtColor?, _ s: ArtColor? = nil, _ w: Double = 1) {
        add(.shape(ArtShape(path: svgPath(d), fill: f, stroke: s, width: w, round: true)))
    }

    private func polygon(_ pts: [(Double, Double)]) -> Path {
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: CGPoint(x: first.0, y: first.1))
        for q in pts.dropFirst() { p.addLine(to: CGPoint(x: q.0, y: q.1)) }
        p.closeSubpath()
        return p
    }

    func poly(_ pts: [(Double, Double)], _ f: ArtColor?, _ s: ArtColor? = nil) {
        add(.shape(ArtShape(path: polygon(pts), fill: f, stroke: s, round: true)))
    }

    /// A polygon stroked in its own fill (rounded corners), the mockup's `RP` and Cubby's faces.
    func rp(_ pts: [(Double, Double)], _ f: ArtColor, _ w: Double) {
        add(.shape(ArtShape(path: polygon(pts), fill: f, stroke: f, width: w, round: true)))
    }

    /// Cubby's `cubbyFlow` trace: invisible unless working.
    func flow(_ d: String, _ color: ArtColor, _ w: Double) {
        add(.shape(ArtShape(path: svgPath(d), fill: nil, stroke: color, width: w, round: true, flow: true)))
    }

    /// Glossy round eye: dark ball with two highlights. Paused gives a sleepy closed curve; approval shifts the gaze.
    func cuteEye(_ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ dark: ArtColor, _ p: CompanionPose, _ gaze: Double? = nil) {
        if p == .paused {
            path("M\(cx - rx) \(cy + 0.5) Q \(cx) \(cy + ry * 0.9) \(cx + rx) \(cy + 0.5)", nil, dark, 1.4)
            return
        }
        let g = p == .approval ? (gaze ?? 1) : 0
        ell(cx + g * 0.4, cy, rx, ry, dark)
        ell(cx - rx * 0.32 + g, cy - ry * 0.34, rx * 0.4, ry * 0.36, pal.light)
        ell(cx + rx * 0.38 + g, cy + ry * 0.38, rx * 0.18, ry * 0.16, pal.light.alpha(80))
    }

    /// Overlapping circles with one shared outline: an outline pass at r+0.9, then a fill pass.
    func puffs(_ list: [(Double, Double, Double)], _ fill: ArtColor, _ outline: ArtColor) {
        for (x, y, r) in list { ell(x, y, r + 0.9, r + 0.9, outline) }
        for (x, y, r) in list { ell(x, y, r, r, fill) }
    }
}

// MARK: - Looks registry

struct ArtViewBox { var x: Double, y: Double, w: Double, h: Double }

extension CompanionLook {
    /// The mockup's `vb` per look.
    var viewBox: ArtViewBox {
        switch self {
        case .sprout: return ArtViewBox(x: -1, y: -3, w: 49, h: 53)
        case .cubby: return ArtViewBox(x: -1, y: 0, w: 48, h: 51)
        case .moss: return ArtViewBox(x: -3, y: -4, w: 52, h: 54)
        case .wren: return ArtViewBox(x: -1, y: -1, w: 50, h: 51)
        case .pup: return ArtViewBox(x: -2, y: -1, w: 52, h: 51)
        case .cap: return ArtViewBox(x: -2, y: -1, w: 50, h: 51)
        case .bloom: return ArtViewBox(x: -2, y: -3, w: 50, h: 53)
        case .bolt: return ArtViewBox(x: -1, y: 0, w: 48, h: 50)
        case .leo: return ArtViewBox(x: -1, y: -1, w: 49, h: 51)
        }
    }
}

/// Built display lists, keyed by everything that changes the drawing (not time).
private final class ArtCache: @unchecked Sendable {
    struct Key: Hashable { var look: CompanionLook; var shape: CubbyShape; var pose: CompanionPose; var palette: CompanionPalette }
    static let shared = ArtCache()
    private let lock = NSLock()
    private var entries: [Key: [ArtNode]] = [:]

    func nodes(_ key: Key) -> [ArtNode] {
        lock.lock(); defer { lock.unlock() }
        if let hit = entries[key] { return hit }
        let builder = ArtBuilder(key.palette)
        drawCompanionLook(key.look, shape: key.shape, pose: key.pose, into: builder)
        if entries.count > 96 { entries.removeAll() }
        entries[key] = builder.nodes
        return builder.nodes
    }
}

/// The display list for one look in one pose and palette.
func companionArt(_ appearance: CompanionAppearance, pose: CompanionPose, palette: CompanionPalette) -> [ArtNode] {
    ArtCache.shared.nodes(.init(look: appearance.look, shape: appearance.drawnShape, pose: pose, palette: palette))
}

// MARK: - Motion

/// CSS timing functions used by the mockup.
enum ArtEasing {
    case linear, easeInOut, easeOut, steps(Int)

    func apply(_ x: Double) -> Double {
        switch self {
        case .linear: return x
        case .easeInOut: return cubicBezier(0.42, 0, 0.58, 1, x)
        case .easeOut: return cubicBezier(0, 0, 0.58, 1, x)
        case .steps(let n): return min(floor(x * Double(n)) / Double(n), 1)
        }
    }

    /// y at x on the CSS cubic-bezier(x1, y1, x2, y2).
    private func cubicBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        func bx(_ t: Double) -> Double { 3 * (1 - t) * (1 - t) * t * x1 + 3 * (1 - t) * t * t * x2 + t * t * t }
        func by(_ t: Double) -> Double { 3 * (1 - t) * (1 - t) * t * y1 + 3 * (1 - t) * t * t * y2 + t * t * t }
        var lo = 0.0, hi = 1.0, t = x
        for _ in 0..<24 {
            t = (lo + hi) / 2
            if bx(t) < x { lo = t } else { hi = t }
        }
        return by(t)
    }
}

/// One keyframe value: translate (fractions of the box), rotate (degrees) and scale.
struct ArtPose2D {
    var tx = 0.0, ty = 0.0, rot = 0.0, sx = 1.0, sy = 1.0
    static func lerp(_ a: ArtPose2D, _ b: ArtPose2D, _ t: Double) -> ArtPose2D {
        ArtPose2D(tx: a.tx + (b.tx - a.tx) * t, ty: a.ty + (b.ty - a.ty) * t, rot: a.rot + (b.rot - a.rot) * t,
                  sx: a.sx + (b.sx - a.sx) * t, sy: a.sy + (b.sy - a.sy) * t)
    }
}

/// A looping keyframe animation (`@keyframes` + duration + timing function).
struct ArtAnimation {
    var keys: [(Double, ArtPose2D)]
    var duration: Double
    var easing: ArtEasing = .easeInOut

    func value(at time: Double) -> ArtPose2D {
        guard duration > 0, let first = keys.first else { return ArtPose2D() }
        let p = (time / duration).truncatingRemainder(dividingBy: 1)
        var previous = first
        for key in keys.dropFirst() {
            if p <= key.0 {
                let span = key.0 - previous.0
                let local = span > 0 ? (p - previous.0) / span : 1
                return ArtPose2D.lerp(previous.1, key.1, easing.apply(local))
            }
            previous = key
        }
        return previous.1
    }
}

private func rotKeys(_ pairs: [(Double, Double)]) -> [(Double, ArtPose2D)] { pairs.map { ($0.0, ArtPose2D(rot: $0.1)) } }
private func tyKeys(_ pairs: [(Double, Double)]) -> [(Double, ArtPose2D)] { pairs.map { ($0.0, ArtPose2D(ty: $0.1)) } }

/// The mockup's whole-figure `@keyframes` (`k-*`).
private enum Figure {
    static let breathe: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.5, ArtPose2D(sx: 1.012, sy: 1.028)), (1.0, ArtPose2D())]
    static let proud: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.5, ArtPose2D(sx: 1.018, sy: 1.034)), (1.0, ArtPose2D())]
    static let tilt: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.3, -6), (0.7, -6), (1, 0)])
    static let dogtilt: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.2, -10), (0.55, -10), (0.65, 6), (0.9, 6), (1, 0)])
    static let cock: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.15, -9), (0.45, -9), (0.55, 7), (0.85, 7), (1, 0)])
    static let peck: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.08, 5), (0.16, -2), (0.22, 3), (0.3, 0), (1, 0)])
    static let hop: [(Double, ArtPose2D)] = tyKeys([(0, 0), (0.4, -0.07), (0.6, -0.07), (1, 0)])
    static let hop2: [(Double, ArtPose2D)] = tyKeys([(0, 0), (0.12, -0.10), (0.24, 0), (0.34, -0.06), (0.45, 0), (1, 0)])
    static let shimmy: [(Double, ArtPose2D)] = rotKeys([(0, -2.5), (0.5, 2.5), (1, -2.5)])
    static let pop: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.25, ArtPose2D(ty: -0.05, sx: 1.02, sy: 1.04)), (0.6, ArtPose2D()), (1.0, ArtPose2D())]
    static let lean: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.5, -2), (1, 0)])
    static let heavy: [(Double, ArtPose2D)] = rotKeys([(0, -1.4), (0.5, 1.4), (1, -1.4)])
    static let nod: [(Double, ArtPose2D)] = tyKeys([(0, 0), (0.3, 0.016), (0.6, -0.01), (1, 0)])
    static let wobble: [(Double, ArtPose2D)] = rotKeys([(0, -2.2), (0.5, 2.2), (1, -2.2)])
    static let squash: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.35, ArtPose2D(sx: 1.07, sy: 0.9)), (0.65, ArtPose2D(sx: 0.96, sy: 1.06)), (1.0, ArtPose2D())]
    static let breeze: [(Double, ArtPose2D)] = rotKeys([(0, -3.5), (0.5, 3.5), (1, -3.5)])
    static let swell: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.4, ArtPose2D(sx: 1.06, sy: 1.06)), (1.0, ArtPose2D())]
    static let hum: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.9, ArtPose2D()), (0.92, ArtPose2D(tx: 0.006, ty: -0.006)), (0.94, ArtPose2D(tx: -0.006)),
                      (0.96, ArtPose2D(tx: 0.004, ty: -0.004)), (1.0, ArtPose2D())]
    static let scan: [(Double, ArtPose2D)] = rotKeys([(0, -3), (0.5, 3), (1, -3)])
    static let roll: [(Double, ArtPose2D)] = [(0.0, ArtPose2D(tx: -0.04)), (0.5, ArtPose2D(tx: 0.04)), (1.0, ArtPose2D(tx: -0.04))]
    static let wiggle: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.25, -5), (0.75, 5), (1, 0)])
    static let patter: [(Double, ArtPose2D)] = tyKeys([(0, 0), (0.5, -0.03), (1, 0)])
    static let jump: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.15, ArtPose2D(sx: 1.06, sy: 0.93)), (0.45, ArtPose2D(ty: -0.11, sx: 0.97, sy: 1.05)),
                       (0.75, ArtPose2D(sx: 1.03, sy: 0.97)), (1.0, ArtPose2D())]
    static let look: [(Double, ArtPose2D)] = rotKeys([(0, 0), (0.25, -2.5), (0.75, 2.5), (1, 0)])
    static let chin: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.5, ArtPose2D(ty: -0.02, rot: -2)), (1.0, ArtPose2D())]
    static let flip: [(Double, ArtPose2D)] = [(0.0, ArtPose2D()), (0.35, ArtPose2D(ty: -0.12, rot: -12)), (0.65, ArtPose2D(rot: 5)), (0.8, ArtPose2D()), (1.0, ArtPose2D())]
}

/// Per-look motion per state (the mockup's "Per-character motion" block). Blocked and waiting have
/// no figure motion; blocked is always still.
func companionFigureMotion(_ look: CompanionLook, _ state: CompanionAvatarState) -> ArtAnimation? {
    switch (look, state) {
    case (.sprout, .idle): return ArtAnimation(keys: Figure.breathe, duration: 3.6)
    case (.sprout, .thinking): return ArtAnimation(keys: Figure.tilt, duration: 3)
    case (.sprout, .working): return ArtAnimation(keys: Figure.shimmy, duration: 0.6)
    case (.sprout, .done): return ArtAnimation(keys: Figure.pop, duration: 1.6)
    case (.moss, .idle): return ArtAnimation(keys: Figure.breathe, duration: 5.5)
    case (.moss, .thinking): return ArtAnimation(keys: Figure.lean, duration: 5)
    case (.moss, .working): return ArtAnimation(keys: Figure.heavy, duration: 2.8)
    case (.moss, .done): return ArtAnimation(keys: Figure.nod, duration: 2.6)
    case (.wren, .idle): return ArtAnimation(keys: Figure.peck, duration: 2.8)
    case (.wren, .thinking): return ArtAnimation(keys: Figure.cock, duration: 2.6)
    case (.wren, .working): return ArtAnimation(keys: Figure.hop, duration: 0.7)
    case (.wren, .done): return ArtAnimation(keys: Figure.hop2, duration: 1.6, easing: .easeOut)
    case (.cap, .idle): return ArtAnimation(keys: Figure.wobble, duration: 3.4)
    case (.cap, .thinking): return ArtAnimation(keys: Figure.tilt, duration: 3.2)
    case (.cap, .working): return ArtAnimation(keys: Figure.squash, duration: 0.7)
    case (.cap, .done): return ArtAnimation(keys: Figure.squash, duration: 1.3)
    case (.bloom, .idle): return ArtAnimation(keys: Figure.breeze, duration: 4.2)
    case (.bloom, .thinking): return ArtAnimation(keys: Figure.tilt, duration: 3.6)
    case (.bloom, .working): return ArtAnimation(keys: Figure.breeze, duration: 2.2)
    case (.bloom, .done): return ArtAnimation(keys: Figure.swell, duration: 1.8)
    case (.bolt, .idle): return ArtAnimation(keys: Figure.hum, duration: 3, easing: .linear)
    case (.bolt, .thinking): return ArtAnimation(keys: Figure.scan, duration: 2, easing: .steps(4))
    case (.bolt, .working): return ArtAnimation(keys: Figure.roll, duration: 1.6)
    case (.bolt, .done): return ArtAnimation(keys: Figure.wiggle, duration: 0.9)
    case (.pup, .idle): return ArtAnimation(keys: Figure.breathe, duration: 3)
    case (.pup, .thinking): return ArtAnimation(keys: Figure.dogtilt, duration: 3)
    case (.pup, .working): return ArtAnimation(keys: Figure.patter, duration: 0.36)
    case (.pup, .done): return ArtAnimation(keys: Figure.jump, duration: 1)
    case (.leo, .idle): return ArtAnimation(keys: Figure.proud, duration: 4.8)
    case (.leo, .thinking): return ArtAnimation(keys: Figure.look, duration: 4.4)
    case (.leo, .working): return ArtAnimation(keys: Figure.proud, duration: 2.4)
    case (.leo, .done): return ArtAnimation(keys: Figure.chin, duration: 2.4)
    case (.cubby, .thinking): return ArtAnimation(keys: Figure.tilt, duration: 2.8)
    case (.cubby, .done): return ArtAnimation(keys: Figure.flip, duration: 1.4)
    default: return nil
    }
}

/// A part's animation in this state (rotation in degrees or translation in view units), or nil when still.
func companionPartMotion(_ part: ArtPart, _ state: CompanionAvatarState) -> ArtAnimation? {
    let swing = { (a: Double, duration: Double) in ArtAnimation(keys: rotKeys([(0, -a), (0.5, a), (1, -a)]), duration: duration) }
    switch part {
    case .wag:
        if state == .blocked { return nil }
        return swing(14, state == .working || state == .done ? 0.45 : 1.6)
    case .flapL: return state == .working ? ArtAnimation(keys: rotKeys([(0, 0), (0.5, 18), (1, 0)]), duration: 0.5) : nil
    case .flapR: return state == .working ? ArtAnimation(keys: rotKeys([(0, 0), (0.5, -18), (1, 0)]), duration: 0.5) : nil
    case .toolL, .toolR: return state == .working ? swing(10, 0.6) : nil
    case .sproutLeaves:
        switch state {
        case .idle, .thinking: return swing(6, 3.2)
        case .working, .done: return swing(6, 0.7)
        default: return nil
        }
    case .cubbyHover:
        if state == .blocked { return nil }
        return ArtAnimation(keys: tyKeys([(0, 0), (0.5, -1.2), (1, 0)]), duration: state == .working ? 1 : 2.6)
    case .cubbyWave: return state == .waiting ? swing(12, 1) : nil
    case .bloomPetals: return state == .working ? ArtAnimation(keys: rotKeys([(0, 0), (1, 360)]), duration: 6, easing: .linear) : nil
    case .mossGlow: return nil // opacity, see `companionGlowOpacity`
    }
}

/// `mossGlow`: the headlamps pulse while working.
func companionGlowOpacity(_ state: CompanionAvatarState, time: Double, still: Bool) -> Double {
    guard state == .working, !still else { return 1 }
    let p = (time / 1.1).truncatingRemainder(dividingBy: 1)
    let half = p < 0.5 ? p * 2 : (1 - p) * 2
    return 1 - 0.45 * ArtEasing.easeInOut.apply(half)
}

/// Whether anything moves: reduce motion (the app preference, the OS setting or the host's) and
/// blocked are still.
func companionMotionStill(state: CompanionAvatarState, reduceMotion: Bool) -> Bool { reduceMotion || state == .blocked }

// MARK: - Rendering

/// Draws `nodes` (viewBox units, already mapped by `context`) at `time`.
func renderCompanionArt(_ nodes: [ArtNode], in context: GraphicsContext, state: CompanionAvatarState, time: Double, still: Bool) {
    for node in nodes {
        switch node {
        case .shape(let shape):
            var phase: CGFloat = 0
            if shape.flow {
                guard state == .working else { continue }
                if !still { phase = CGFloat(-4.6 * (time / 0.8).truncatingRemainder(dividingBy: 1)) }
            }
            if let fill = shape.fill { context.fill(shape.path, with: .color(fill.color)) }
            if let stroke = shape.stroke {
                let style = StrokeStyle(lineWidth: shape.width, lineCap: shape.round ? .round : .butt,
                                        lineJoin: shape.round ? .round : .miter, dash: shape.flow ? [1.2, 2.8] : [], dashPhase: phase)
                context.stroke(shape.path, with: .color(stroke.color), style: style)
            }
        case .group(let transform, let part, let origin, let children):
            var inner = context
            inner.concatenate(transform)
            if let part, !still {
                if part == .mossGlow {
                    inner.opacity *= companionGlowOpacity(state, time: time, still: still)
                } else if let motion = companionPartMotion(part, state) {
                    let v = motion.value(at: time)
                    if v.rot != 0 { inner.concatenate(artRotate(v.rot, origin.x, origin.y)) }
                    if v.ty != 0 || v.tx != 0 { inner.translateBy(x: v.tx, y: v.ty) }
                }
            }
            renderCompanionArt(children, in: inner, state: state, time: time, still: still)
        }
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
