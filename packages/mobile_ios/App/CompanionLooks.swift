import Foundation
import CoreGraphics

/*
 * The nine v2 looks, ported 1:1 from `mockups/companion-looks.js` (`cubby` + `cubbyShape`, `sprout`,
 * `moss`, `wren`, `cap`, `bloom`, `bolt`, `leo`, `pup`). Coordinates, path data and color mixes
 * follow the mockup line for line so the art can be diffed against it; `mix(a, b, t)` is CSS
 * `color-mix(in srgb, a (1-t), b t)` and `alpha(c, s)` is `c` at `s`% opacity. Classes that animate
 * in the mockup are `part` groups with the same transform origin.
 */

private typealias Pt = (Double, Double)

private func mix(_ a: ArtColor, _ b: ArtColor, _ t: Double) -> ArtColor { a.mix(b, t) }
private func alpha(_ c: ArtColor, _ percent: Double) -> ArtColor { c.alpha(percent) }
private let W = ArtColor.white
private let K = ArtColor.black

/// Theme roles as the mockup names them: BG/TEXT are the dark/light poles.
private struct Roles {
    let BG, TEXT, ACCENT, WARNING, DANGER, BORDER, MUTED: ArtColor
    init(_ p: CompanionPalette) {
        BG = p.dark; TEXT = p.light; ACCENT = p.accent; WARNING = p.warning; DANGER = p.danger; BORDER = p.border; MUTED = p.muted
    }
    /// `forestGreens()`.
    var deep: ArtColor { mix(ACCENT, BG, 0.28) }
    var mid: ArtColor { mix(ACCENT, mix(BG, MUTED, 0.55), 0.12) }
    var lit: ArtColor { mix(mix(ACCENT, TEXT, 0.28), ACCENT, 0.42) }
}

private func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

/// Draws `look` (Cubby with `shape`) in `pose` into `b`.
func drawCompanionLook(_ look: CompanionLook, shape: CubbyShape, pose: CompanionPose, into b: ArtBuilder) {
    switch look {
    case .cubby: if shape == .cube { cubby(b, pose) } else { cubbyShape(b, pose, shape) }
    case .sprout: sprout(b, pose)
    case .moss: moss(b, pose)
    case .wren: wren(b, pose)
    case .cap: cap(b, pose)
    case .bloom: bloom(b, pose)
    case .bolt: bolt(b, pose)
    case .leo: leo(b, pose)
    case .pup: pup(b, pose)
    }
}

// MARK: - Sprout v4: seedling hatching from its seed

private func sprout(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, MUTED = r.MUTED
    let pa = p == .paused, ap = p == .approval
    let d: Double = pa ? 2.2 : 0
    let body = mix(ACCENT, TEXT, 0.16), bodyHi = mix(ACCENT, TEXT, 0.4), bodyOut = mix(ACCENT, BG, 0.45), dark = mix(BG, MUTED, 0.06)
    let leafA = mix(ACCENT, BG, 0.08), leafB = mix(ACCENT, TEXT, 0.12), vein = alpha(mix(ACCENT, BG, 0.55), 80), stem = mix(ACCENT, BG, 0.25)
    let shell = mix(mix(WARNING, DANGER, 0.18), mix(TEXT, MUTED, 0.5), 0.45)
    let shellDk = mix(shell, BG, 0.35), shellHi = mix(shell, TEXT, 0.4), shellOut = mix(shell, BG, 0.5)
    let root = mix(shell, BG, 0.2)
    b.ell(23, 48.4, 16, 2, alpha(K, 26))
    // roots
    b.path("M15 45.6 Q 11 47 8.6 46 M31 45.6 Q 35 47.2 37.6 45.8 M20 47 Q 19 49 17.2 49.2", nil, root, 1.1)
    // broken shell top lying beside it
    b.path("M37.6 46.6 C 37.4 42.6, 44.6 41.8, 46 45.6 L 44.6 44.8 L 43.2 46.4 L 41.6 45.2 L 40 46.8 Z", shell, shellOut)
    b.path("M38.8 44.4 Q 40.6 42.8 43 43", nil, alpha(shellHi, 80), 0.7)
    // leaves on top (behind the body), sway
    let lr: Double = pa ? -40 : 0, rr: Double = pa ? 40 : 0, ty = 11 + d
    b.path("M23 \(ty + 3) Q 22.4 \(ty - 1) 23 \(ty - 4)", nil, stem, 2)
    b.group(part: .sproutLeaves, origin: (23, ty - 4)) {
        b.group(artRotate(lr, 23, ty - 4)) {
            b.path("M23 \(ty - 4) C 17.6 \(ty - 2.4), 10.4 \(ty - 4.4), 8.6 \(ty - 10.6) C 15.4 \(ty - 12.6), 21.6 \(ty - 10), 23 \(ty - 4) Z", leafA, bodyOut)
            b.path("M22.4 \(ty - 4.6) Q 16.4 \(ty - 6.6) 10.4 \(ty - 9.8)", nil, vein, 0.8)
            b.path("M18.6 \(ty - 6.2) L 17.2 \(ty - 4.2) M15.2 \(ty - 7.6) L 13.4 \(ty - 6) M18.6 \(ty - 6.2) L 18.4 \(ty - 8.8) M15.2 \(ty - 7.6) L 15.4 \(ty - 10)",
                   nil, alpha(vein, 60), 0.55)
            b.ell(13.4, ty - 9.4, 2, 0.7, alpha(W, 24))
        }
        b.group(artRotate(rr, 23, ty - 4)) {
            b.path("M23 \(ty - 4) C 28 \(ty - 4.6), 35.4 \(ty - 8), 37 \(ty - 14) C 30.4 \(ty - 15), 24.6 \(ty - 11), 23 \(ty - 4) Z", leafB, bodyOut)
            b.path("M23.6 \(ty - 4.6) Q 29.4 \(ty - 8.6) 35.4 \(ty - 13.2)", nil, vein, 0.8)
            b.path("M27.8 \(ty - 7.4) L 29.4 \(ty - 5.8) M31.2 \(ty - 10) L 33 \(ty - 9) M27.8 \(ty - 7.4) L 27.4 \(ty - 9.8) M31.2 \(ty - 10) L 30.8 \(ty - 12.4)",
                   nil, alpha(vein, 60), 0.55)
        }
    }
    // body
    b.path("M23 \(ty) C 33.4 \(ty), 37.6 \(ty + 9), 37.4 \(ty + 18) L 37.4 40 L 8.6 40 L 8.6 \(ty + 18) C 8.4 \(ty + 9), 12.6 \(ty), 23 \(ty) Z", body, bodyOut)
    b.path("M11.4 \(ty + 12) C 12 \(ty + 5), 16 \(ty + 2), 21 \(ty + 1.6)", nil, alpha(bodyHi, 80), 1.8)
    b.ell(12.6, ty + 15, 0.8, 0.8, alpha(W, 40))
    // face
    let fy = ty + 12
    b.cuteEye(17.4, fy, 3, 3.6, dark, p)
    b.cuteEye(28.6, fy, 3, 3.6, dark, p)
    b.ell(13, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40))
    b.ell(33, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40))
    if pa { b.path("M21.2 \(fy + 6) Q 23 \(fy + 4.9) 24.8 \(fy + 6)", nil, dark, 1.1) }
    else { b.path("M20.8 \(fy + 4.6) Q 23 \(fy + 7.2) 25.2 \(fy + 4.6) Q 23 \(fy + 5.6) 20.8 \(fy + 4.6) Z", dark, dark, 0.8) }
    // seed shell (lower half) with a cracked rim, speckles and a sheen
    b.path("M5.6 33.4 L 8.6 30.6 L 11.6 33.8 L 15 30.4 L 18.8 33.6 L 23 30.2 L 27.2 33.6 L 31 30.4 L 34.4 33.8 L 37.4 30.6 L 40.4 33.4 C 41.6 41.4, 35.6 47.4, 23 47.4 C 10.4 47.4, 4.4 41.4, 5.6 33.4 Z",
           shell, shellOut)
    b.path("M7.4 38 C 8.4 43.4, 13.6 46, 19 46.4", nil, alpha(shellHi, 70), 1.4)
    b.path("M36.6 37 C 36 42, 32.4 45, 28 46", nil, alpha(shellDk, 70), 1.6)
    let speckles: [(Double, Double, Double)] = [(12.6, 37.6, 0.7), (17.6, 40.4, 0.55), (26.6, 38.4, 0.65), (31.8, 41.2, 0.7), (21.6, 44, 0.5), (35, 36.6, 0.5), (10.6, 42, 0.5)]
    for (x, y, rad) in speckles { b.ell(x, y, rad, rad * 0.8, alpha(shellDk, 80)) }
    // leaf hands gripping the rim (right one waves when it needs you)
    b.path("M9.4 32.4 C 6.4 31.2, 5 33.2, 6.6 35.2 C 8.4 36, 10.6 35, 11.4 33.4 Z", leafB, bodyOut)
    if ap {
        b.group(part: .cubbyWave, origin: (35, 31)) {
            b.path("M35.6 30 C 37.4 26.4, 40.6 25.6, 41.8 27.6 C 41.4 30, 38.4 31.6, 35.6 31.2 Z", leafB, bodyOut)
        }
    } else {
        b.path("M36.6 32.4 C 39.6 31.2, 41 33.2, 39.4 35.2 C 37.6 36, 35.4 35, 34.6 33.4 Z", leafB, bodyOut)
    }
}

// MARK: - Cubby v3: a solid jade block built from the Verde logo

private func cubby(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, DANGER = r.DANGER, MUTED = r.MUTED
    let pa = p == .paused, ap = p == .approval
    let sq: Double = pa ? 1.6 : 0
    let T: Pt = (23, 5.4 + sq * 1.6), UR: Pt = (39.6, 14.8 + sq), LR: Pt = (39.6, 34), B: Pt = (23, 43.4)
    let LL: Pt = (6.4, 34), UL: Pt = (6.4, 14.8 + sq), C: Pt = (23, 24.2 + sq)
    let top = mix(ACCENT, TEXT, 0.38), left = mix(ACCENT, TEXT, 0.06), right = mix(ACCENT, BG, 0.32)
    let edge = mix(ACCENT, BG, 0.55), groove = mix(ACCENT, BG, 0.5), glowc = mix(ACCENT, TEXT, 0.62), dark = mix(BG, MUTED, 0.06)
    let gaze: Double = ap ? 0.8 : 0
    b.ell(23, 48.4, 15, 2, alpha(K, 28))
    b.group(artRotate(ap ? 5 : 0, 23, 44)) {
        b.group(part: .cubbyHover) {
            // feet + arms (behind the block)
            b.ell(16.6, 45.6, 3.2, 2, mix(right, BG, 0.15), edge)
            b.ell(29.4, 45.6, 3.2, 2, mix(right, BG, 0.15), edge)
            b.ell(4.4, 30.6, 2.4, 3.4, left, edge)
            if ap {
                b.group(part: .cubbyWave, origin: (40, 26)) { b.ell(43.2, 20.4, 2.4, 3.4, right, edge) }
            } else {
                b.ell(41.6, 30.6, 2.4, 3.4, right, edge)
            }
            // the block: dark rim, then the three faces with rounded edges
            b.rp([T, UR, LR, B, LL, UL], edge, 5)
            b.rp([T, UR, C, UL], top, 3.2)
            b.rp([UL, C, B, LL], left, 3.2)
            b.rp([UR, LR, B, C], right, 3.2)
            // bevels and gloss
            b.path("M\(UL.0 + 1) \(UL.1 + 0.4) L \(C.0) \(C.1 - 0.4) L \(UR.0 - 1) \(UR.1 + 0.4)", nil, alpha(W, 34), 1)
            b.path("M\(C.0) \(C.1 + 0.6) L \(B.0) \(B.1 - 1.4)", nil, alpha(W, 18), 0.8)
            b.group(artRotate(-30, 16, 10.6)) { b.ell(16, 10.6 + sq, 4.6, 1.5, alpha(W, 34)) }
            b.ell(23.6, 8.4 + sq, 1, 0.6, alpha(W, 45))
            b.path("M8.6 18.4 L 8.6 28", nil, alpha(W, 22), 1.4)
            // engraved logo traces running to the eyes and the mouth
            let eL: Pt = (16.4, 24 + sq), eR: Pt = (29.6, 24 + sq), m: Pt = (23, 37.4)
            let dL: Pt = (UL.0 + 4.6, UL.1 + 2.66), dR: Pt = (UR.0 - 4.6, UR.1 + 2.66)
            let tr = "M\(UL.0 + 1.2) \(UL.1 + 0.7) L \(dL.0) \(dL.1) M\(UR.0 - 1.2) \(UR.1 + 0.7) L \(dR.0) \(dR.1) M\(B.0) \(B.1 - 1.6) L \(m.0) \(m.1 + 1.2)"
            b.path(tr, nil, groove, 2)
            b.path(tr, nil, alpha(glowc, pa ? 20 : 55), 0.8)
            if !pa { b.flow(tr, TEXT, 0.9) }
            for (x, y) in [dL, dR, m] {
                b.ell(x, y, 1.5, 1.5, groove)
                b.ell(x, y, 0.8, 0.8, pa ? alpha(glowc, 30) : glowc)
            }
            // face: glossy eyes in soft sockets, blush, smile
            for (x, y) in [eL, eR] { b.ell(x, y + 0.3, 4.2, 4.7, alpha(edge, 45)) }
            b.cuteEye(eL.0, eL.1, 3.4, 3.9, dark, p, gaze)
            b.cuteEye(eR.0, eR.1, 3.4, 3.9, dark, p, gaze)
            b.ell(11.6, 29.6 + sq * 0.5, 2.4, 1.3, alpha(DANGER, 42))
            b.ell(34.4, 29.6 + sq * 0.5, 2.4, 1.3, alpha(DANGER, 42))
            if pa { b.path("M21 \(31.6 + sq * 0.4) Q 23 \(30.4 + sq * 0.4) 25 \(31.6 + sq * 0.4)", nil, dark, 1.1) }
            else { b.path("M20.4 29.8 Q 23 33.2 25.6 29.8 Q 23 30.8 20.4 29.8 Z", dark, dark, 0.8) }
        }
    }
}

// MARK: - Cubby shapes (Cubby look only)

private func starPts(_ n: Int, _ r1: Double, _ r2: Double, _ cx: Double, _ cy: Double, _ rot: Double) -> [Pt] {
    (0..<(n * 2)).map { i in
        let a = rot + Double.pi * Double(i) / Double(n), rad = i % 2 == 1 ? r2 : r1
        return (round2(cx + cos(a) * rad), round2(cy + sin(a) * rad))
    }
}

private func ngon(_ n: Int, _ rad: Double, _ cx: Double, _ cy: Double, _ rot: Double) -> [Pt] {
    (0..<n).map { i in
        let a = rot + Double.pi * 2 * Double(i) / Double(n)
        return (round2(cx + cos(a) * rad), round2(cy + sin(a) * rad))
    }
}

/// `CUBBY_SHAPES[shape].gl`: where the gloss sits (default 15, 13).
private func cubbyGloss(_ shape: CubbyShape) -> Pt {
    switch shape {
    case .circle: return (15.6, 13.6)
    case .sparkle: return (20, 17.6)
    case .heart: return (14, 15)
    case .drop: return (18.4, 18.6)
    case .pill: return (13, 18.4)
    case .triangle: return (19.4, 21)
    case .house: return (16, 16)
    case .cog: return (16, 14.6)
    case .hexagon: return (15.6, 14)
    default: return (15, 13)
    }
}

/// `CUBBY_SHAPES[shape].fy`: face offset.
private func cubbyFaceOffset(_ shape: CubbyShape) -> Double {
    switch shape {
    case .heart: return -1.4
    case .drop: return 3
    case .triangle: return 5
    case .house: return 1.6
    default: return 0
    }
}

/// `CUBBY_SHAPES[shape].g(f)`: the body silhouette in `f`.
private func cubbyGlyph(_ b: ArtBuilder, _ shape: CubbyShape, _ f: ArtColor) {
    switch shape {
    case .cube, .circle:
        b.ell(23, 24, 17, 17, f)
    case .blob:
        b.path("M12 13 C 16 5.6, 28.6 5.4, 32.4 10.6 C 40.4 9.6, 43.6 19.6, 38.6 25 C 42.4 32.4, 36.4 41.6, 28.4 38.4 C 24.4 44.6, 12.4 42.6, 11.2 35.4 C 4 33.4, 3.6 22.4, 9.8 19.8 C 8 16.6, 9.2 14.4, 12 13 Z", f)
    case .square:
        b.group(artRotate(-9, 23, 24)) { b.rp([(10, 11), (36, 11), (36, 37), (10, 37)], f, 7) }
    case .sparkle:
        b.path("M23 5 Q 26.4 20.6 42 24 Q 26.4 27.4 23 43 Q 19.6 27.4 4 24 Q 19.6 20.6 23 5 Z", f, f, 5)
    case .clover:
        for (x, y) in [(16.4, 17.4), (29.6, 17.4), (16.4, 30.6), (29.6, 30.6)] { b.ell(x, y, 8.6, 8.6, f) }
        b.ell(23, 24, 9, 9, f)
    case .heart:
        b.path("M23 41.6 C 10 33.6, 4.6 25.6, 5.6 17.4 C 6.6 10, 15.4 6.8, 23 13.8 C 30.6 6.8, 39.4 10, 40.4 17.4 C 41.4 25.6, 36 33.6, 23 41.6 Z", f)
    case .flower:
        for (x, y) in ngon(6, 10.4, 23, 24, -Double.pi / 2) { b.ell(x, y, 8, 8, f) }
        b.ell(23, 24, 11, 11, f)
    case .drop:
        b.path("M23 5.6 C 30.4 14.6, 39.6 22, 39.6 30.4 C 39.6 38.4, 32.4 43.4, 23 43.4 C 13.6 43.4, 6.4 38.4, 6.4 30.4 C 6.4 22, 15.6 14.6, 23 5.6 Z", f)
    case .pill:
        b.box(4.6, 13.4, 36.8, 22.6, 11.3, f)
    case .triangle:
        b.rp([(23, 9), (39.6, 38.4), (6.4, 38.4)], f, 8)
    case .house:
        b.rp([(23, 8), (39.4, 19.6), (34.2, 38.6), (11.8, 38.6), (6.6, 19.6)], f, 7)
    case .cog:
        b.rp(starPts(8, 18.4, 13.4, 23, 24, -Double.pi / 2), f, 4)
    case .hexagon:
        b.rp(ngon(6, 16.6, 23, 24, 0), f, 7)
    }
}

private func cubbyShape(_ b: ArtBuilder, _ p: CompanionPose, _ shape: CubbyShape) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, DANGER = r.DANGER, MUTED = r.MUTED
    let pa = p == .paused, ap = p == .approval, fy = cubbyFaceOffset(shape)
    let body = mix(ACCENT, TEXT, 0.08), rim = mix(ACCENT, BG, 0.42), feet = mix(ACCENT, BG, 0.3), dark = mix(BG, MUTED, 0.06)
    let gaze: Double = ap ? 0.8 : 0
    b.ell(23, 48.4, 14, 2, alpha(K, 28))
    b.group(artRotate(ap ? 5 : 0, 23, 44)) {
        b.group(part: .cubbyHover) {
            // translate(0 1.6) scale(1 .94) about 23 44 when blocked
            let squish = CGAffineTransform(translationX: 23, y: 44).translatedBy(x: 0, y: pa ? 1.6 : 0)
                .scaledBy(x: 1, y: pa ? 0.94 : 1).translatedBy(x: -23, y: -44)
            b.group(squish) {
                b.ell(17, 45.2, 3.2, 2, feet)
                b.ell(29, 45.2, 3.2, 2, feet)
                b.group(CGAffineTransform(translationX: 0, y: 1.8)) { cubbyGlyph(b, shape, rim) }
                cubbyGlyph(b, shape, body)
                let (gx, gy) = cubbyGloss(shape)
                b.group(artRotate(-28, gx, gy)) { b.ell(gx, gy, 4, 1.6, alpha(W, 34)) }
                b.ell(gx + 5, gy - 1.6, 0.8, 0.8, alpha(W, 45))
                let ey = 22.6 + fy
                b.cuteEye(18.4, ey, 3.1, 3.6, dark, p, gaze)
                b.cuteEye(27.6, ey, 3.1, 3.6, dark, p, gaze)
                b.ell(13.6, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40))
                b.ell(32.4, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40))
                if pa { b.path("M21.2 \(ey + 7) Q 23 \(ey + 5.9) 24.8 \(ey + 7)", nil, dark, 1.1) }
                else { b.path("M20.8 \(ey + 5.4) Q 23 \(ey + 8.2) 25.2 \(ey + 5.4) Q 23 \(ey + 6.3) 20.8 \(ey + 5.4) Z", dark, dark, 0.8) }
            }
        }
    }
}

// MARK: - Moss v2: a gentle mossy giant

private func moss(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, BORDER = r.BORDER, MUTED = r.MUTED
    let tone = mix(ACCENT, WARNING, 0.3), body = mix(MUTED, tone, 0.16), outline = mix(BORDER, tone, 0.22), panel = mix(BG, MUTED, 0.55)
    let deep = mix(ACCENT, BG, 0.28), mid = mix(ACCENT, panel, 0.12), lit = mix(mix(ACCENT, TEXT, 0.28), ACCENT, 0.42)
    let seam = mix(body, BG, 0.45), hi = alpha(W, 9), rivet = mix(body, TEXT, 0.22), metalDk = mix(body, BG, 0.22)
    let pa = p == .paused, ap = p == .approval
    let d: Double = pa ? 1.2 : 0, gaze: Double = ap ? 1.1 : 0, tilt: Double = ap ? 4 : (pa ? -3 : 0)
    let glow = mix(WARNING, TEXT, 0.35), core = mix(WARNING, TEXT, 0.72)
    b.ell(23, 48.4, 22, 2.2, alpha(K, 24))
    // torso: broad barrel chest, slightly narrower at the hips
    b.path("M4 28 Q 4 22.6 10 22.2 L 36 22.2 Q 42 22.6 42 28 L 40 43 Q 39.4 47 35 47 L 11 47 Q 6.6 47 6 43 Z", body, outline)
    b.path("M9 25 Q 23 23.6 37 25", nil, hi, 1.4)
    b.path("M11 38 Q 23 39.6 35 38", nil, seam, 0.8)
    b.ell(23, 32, 3.2, 3.2, metalDk, outline)
    b.ell(23, 32, 1.5, 1.5, alpha(WARNING, 55))
    for x in [14.0, 32.0] { b.ell(x, 40.8, 1, 1, rivet) }
    // chest moss patches + a drip
    b.puffs([(33.4, 42.4, 1.9), (35.8, 41.4, 1.5)], deep, mix(deep, BG, 0.3))
    // arms: shoulder caps, heavy forearms, fists
    for (sx, dir) in [(3.6, -1.0), (42.4, 1.0)] {
        b.box(sx - 4.2, 28, 8.4, 13, 3.6, metalDk, outline)
        b.path("M\(sx - 3.4) 34.5 L \(sx + 3.4) 34.5", nil, seam, 0.8)
        b.ell(sx, 43.2, 5, 4.2, body, outline)
        b.path("M\(sx - 1.4) 41.8 L \(sx - 1.4) 45.2 M\(sx + 1.4) 41.8 L \(sx + 1.4) 45.2", nil, seam, 0.7)
        b.ell(sx + dir * 0.4, 26.2, 6.2, 5, body, outline)
        b.path("M\(sx - 4) 24.2 Q \(sx) 22 \(sx + 4) 24.2", nil, hi, 1.2)
        for a in [-2.8, 0, 2.8] { b.ell(sx + a, 29.6, 0.7, 0.7, rivet) }
    }
    // moss blanket over the shoulders with drips
    b.puffs([(3, 22.6, 3.4), (7.6, 22.4, 3.2), (12.4, 23, 3.4), (33.6, 23, 3.4), (38.4, 22.4, 3.2), (43, 22.6, 3.4), (17, 24, 2.6), (29, 24, 2.6)],
            mid, mix(mid, BG, 0.35))
    b.ell(6, 21.4, 2.2, 1.3, lit)
    b.ell(39.6, 21.4, 2.4, 1.3, lit)
    b.ell(12.6, 22.6, 1.6, 1, deep)
    b.ell(34, 23.2, 1.8, 1.1, deep)
    let drips: [(Double, Double, Double)] = [(1.4, 25, 3.4), (9.6, 25.4, 4.6), (14.6, 26, 2.6), (36.6, 25.4, 3), (44.2, 25, 4.2), (30.4, 26, 3.4)]
    for (x, y, l) in drips {
        b.path("M\(x - 1) \(y) L \(x - 0.6) \(y + l - 1) Q \(x) \(y + l + 0.6) \(x + 0.6) \(y + l - 1) L \(x + 1) \(y) Z", mid)
    }
    // sprout on the left shoulder, daisy on the right
    b.path("M6.6 20 Q 6.2 16.6 7 14.6", nil, deep, 1.1)
    b.path("M7 15.6 C 4.6 15.8, 2.6 14.4, 2.4 12.4 C 4.8 12, 6.6 13.4, 7 15.6 Z", lit)
    b.path("M7 15.2 C 8.6 14.2, 10.6 13.6, 11.6 14.6 C 10.4 16.4, 8.4 16.4, 7 15.2 Z", mid)
    for i in 0..<6 {
        let a = Double(i) * Double.pi / 3
        b.ell(round2(39.4 + cos(a) * 1.7), round2(18.6 + sin(a) * 1.7), 1.1, 1.1, mix(TEXT, WARNING, 0.1))
    }
    b.ell(39.4, 18.6, 1.1, 1.1, WARNING)
    b.path("M39.4 20.2 L 39.6 21.6", nil, deep, 0.8)
    // head: bullet dome + jutting jaw, tilts a little when it needs you
    b.group(artRotate(tilt, 23, 22)) {
        b.group(CGAffineTransform(translationX: 0, y: d)) {
            b.box(19, 19, 8, 5, 2, metalDk)
            b.ell(12.6, 12.6, 2.3, 2.6, metalDk, outline)
            b.ell(33.4, 12.6, 2.3, 2.6, metalDk, outline)
            b.ell(12.4, 12.6, 0.8, 0.8, rivet)
            b.ell(33.6, 12.6, 0.8, 0.8, rivet)
            b.path("M13.6 11.6 C 13.6 -2.2, 32.4 -2.2, 32.4 11.6 L 33.4 18.4 Q 33.6 22.6, 29.6 22.8 L 16.4 22.8 Q 12.4 22.6 12.6 18.4 Z", body, outline)
            b.path("M27 2.4 Q 29.6 4 30.6 7", nil, hi, 1.6)
            // moss tuft on the left of the dome with drips, mushroom on the right
            b.puffs([(15.4, 4.6, 2.4), (18.4, 2.2, 2.8), (22.2, 1.2, 2.6), (25.4, 1.6, 1.8)], mid, mix(mid, BG, 0.35))
            b.ell(17.6, 1.4, 1.6, 0.9, lit)
            b.ell(22, 0.2, 1.4, 0.8, lit)
            b.ell(15, 5.4, 1.1, 0.8, deep)
            b.path("M14.6 6.2 L 14.9 8.6 Q 15.3 9.4 15.7 8.6 L 16 6.2 Z", mid)
            b.path("M19.6 4.4 L 19.8 6 Q 20.2 6.6 20.6 6 L 20.8 4.4 Z", mid)
            b.box(28.3, 1.2, 1.4, 2.8, 0.6, mix(TEXT, WARNING, 0.12))
            b.path("M26.6 1.9 Q 29 -1.9 31.4 1.9 Z", mix(DANGER, WARNING, 0.35))
            b.ell(28.2, 0.5, 0.45, 0.45, alpha(W, 70))
            b.ell(29.9, 1, 0.35, 0.35, alpha(W, 70))
            // brow ridge
            b.box(14.2, 8.4, 17.6, 2.6, 1.3, metalDk)
            b.path("M15.4 8.8 L 30.6 8.8", nil, hi, 0.6)
            // headlamp eyes
            for x in [18.6, 27.4] {
                b.ell(x, 13, 3.4, 3.2, mix(BG, body, 0.35), outline)
                if pa {
                    b.path("M\(x - 2.2) 13.4 Q \(x) 14.6 \(x + 2.2) 13.4", nil, mix(BG, WARNING, 0.45), 1.1)
                } else {
                    b.group(part: .mossGlow) {
                        b.ell(x, 13, 4.6, 4.4, alpha(WARNING, 14))
                        b.ell(x + gaze, 13, 2.4, 2.3, glow)
                        b.ell(x + gaze, 13, 1.3, 1.2, core)
                    }
                    b.ell(x - 1 + gaze, 12, 0.7, 0.6, alpha(W, 75))
                }
            }
            // jaw: seam, grille slots, chin
            b.path("M13.4 17.4 Q 23 18.8 32.6 17.4", nil, seam, 0.8)
            for x in [19.4, 22.3, 25.2] { b.box(x, 19.2, 1.4, 2, 0.6, seam) }
        }
    }
}

// MARK: - Wren v3: wren on a leafy twig

private func wren(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, BORDER = r.BORDER, MUTED = r.MUTED
    let deep = r.deep, mid = r.mid, lit = r.lit
    let body = mix(mix(ACCENT, WARNING, 0.5), TEXT, 0.22), bodyDk = mix(body, BG, 0.28), outline = mix(BORDER, ACCENT, 0.4)
    let belly = mix(TEXT, WARNING, 0.1), scallop = alpha(mix(belly, WARNING, 0.5), 70), wing = mix(body, BG, 0.2), bar = alpha(mix(BG, body, 0.4), 55)
    let beak = mix(WARNING, DANGER, 0.22), dark = mix(BG, MUTED, 0.08), bark = mix(mix(WARNING, DANGER, 0.3), BG, 0.55), berry = mix(DANGER, WARNING, 0.1)
    let pa = p == .paused
    let d: Double = pa ? 1.5 : 0
    b.ell(23, 49, 17, 1.6, alpha(K, 22))
    // cocked tail behind the body, with bars
    b.group(artRotate(pa ? 18 : 0, 36, 34)) {
        b.path("M34 31 C 38 24, 42 15.4, 46.6 11.6 C 48.8 14.6, 47 22.4, 41 33 Z", bodyDk, outline)
        b.path("M41.6 22.4 L 46 23.6 M43.4 18 L 47.2 19 M39.8 26.6 L 44.2 28", nil, bar, 0.9)
    }
    // crest tuft
    b.path("M22.5 \(10 + d) C 18.5 \(6 + d), 19.5 \(1 + d), 23.5 \(2.5 + d) C 25.2 \(5 + d), 24.8 \(7.8 + d), 22.5 \(10 + d) Z", mix(body, ACCENT, 0.4))
    b.path("M24 \(10 + d) C 26 \(5 + d), 30.5 \(4 + d), 31 \(6.8 + d) C 29.5 \(9.2 + d), 26.8 \(10.4 + d), 24 \(10 + d) Z", mix(body, ACCENT, 0.25))
    // twig with leaves and berries
    b.path("M1 45.6 Q 14 43.6 23 45 Q 34 46.6 45 44.2", nil, bark, 2.4)
    b.path("M37 45.4 Q 40 48 42.6 48.2", nil, bark, 1.2)
    b.path("M5 45 C 3.6 41.4, 5.4 38.4, 9 38 C 9.4 41.6, 7.6 44.4, 5 45 Z", mid, mix(mid, BG, 0.35))
    b.path("M5.4 44.6 Q 6.8 41.4 8.6 38.6", nil, alpha(deep, 70), 0.5)
    b.path("M40.6 44.8 C 43.6 42.6, 46.6 43.4, 47.2 46 C 44.6 47.6, 42 47.2, 40.6 44.8 Z", lit, mix(lit, BG, 0.35))
    b.ell(11.4, 47, 1.3, 1.3, berry)
    b.ell(13.6, 47.6, 1.1, 1.1, mix(berry, BG, 0.15))
    b.ell(11, 46.6, 0.4, 0.4, alpha(W, 70))
    b.path("M12.4 45.2 L 12.4 46", nil, bark, 0.5)
    // body
    b.ell(23, 28.5, 19, 18, body, outline)
    b.path("M8 20 C 10 12.6, 16 10.6, 23 10.5", nil, alpha(TEXT, 22), 1.8)
    b.ell(23, 37, 11.5, 8.2, belly)
    let scallops: [Pt] = [(18, 33.4), (23, 32.6), (28, 33.4), (15.6, 37.6), (20.4, 37), (25.6, 37), (30.4, 37.6), (18, 41.2), (23, 41), (28, 41.2)]
    for (x, y) in scallops { b.path("M\(x - 1.4) \(y) Q \(x) \(y + 1.3) \(x + 1.4) \(y)", nil, scallop, 0.6) }
    // wings with bars, flap while working
    b.group(part: .flapL, origin: (8, 28)) {
        b.path("M8 27 Q 0.5 33 4.5 41 Q 10.5 39.5 10.8 32 Q 10.5 28 8 27 Z", wing, outline)
        b.path("M4.4 33.6 L 9.4 33 M3.8 36.6 L 9.6 36 M5 39.4 L 9.6 38.6", nil, bar, 0.7)
    }
    b.group(part: .flapR, origin: (38, 28)) {
        b.path("M38 27 Q 45.5 33 41.5 41 Q 35.5 39.5 35.2 32 Q 35.5 28 38 27 Z", wing, outline)
        b.path("M41.6 33.6 L 36.6 33 M42.2 36.6 L 36.4 36 M41 39.4 L 36.4 38.6", nil, bar, 0.7)
    }
    // toes gripping the twig
    for x in [18.4, 27.6] {
        b.path("M\(x - 1.6) 46.8 Q \(x - 1.4) 44.4 \(x) 44.6 Q \(x + 1.4) 44.4 \(x + 1.6) 46.8 M\(x) 44.6 L \(x) 47", nil, beak, 1)
    }
    // pale eyebrow stripes, eyes, blush, beak
    let e = d * 0.4
    b.path("M10.8 \(19.6 + e) Q 15.6 \(16.8 + e) 20.2 \(19.4 + e)", nil, alpha(belly, 80), 1.2)
    b.path("M25.8 \(19.4 + e) Q 30.4 \(16.8 + e) 35.2 \(19.6 + e)", nil, alpha(belly, 80), 1.2)
    b.cuteEye(15.8, 25 + e, 4, 4.6, dark, p)
    b.cuteEye(30.2, 25 + e, 4, 4.6, dark, p)
    b.ell(10.8, 31.5, 3, 1.7, alpha(DANGER, 42))
    b.ell(35.2, 31.5, 3, 1.7, alpha(DANGER, 42))
    b.path("M20.4 29.3 Q 23 28.1 25.6 29.3 Q 24 32.8 23 32.8 Q 22 32.8 20.4 29.3 Z", beak, mix(BG, WARNING, 0.5))
    b.ell(22, 29.4, 0.8, 0.35, alpha(W, 45))
}

// MARK: - Cap v2: storybook toadstool

private func cap(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, BORDER = r.BORDER, MUTED = r.MUTED
    let red = mix(mix(DANGER, WARNING, 0.28), MUTED, 0.12), redDk = mix(red, BG, 0.3), redHi = mix(red, TEXT, 0.35)
    let spot = mix(TEXT, WARNING, 0.08), spotSh = alpha(mix(BG, DANGER, 0.5), 35), stem = mix(TEXT, WARNING, 0.14), stemSh = mix(stem, MUTED, 0.3)
    let gill = mix(stem, WARNING, 0.2), outline = mix(BORDER, DANGER, 0.3), dark = mix(BG, MUTED, 0.08)
    let mid = mix(ACCENT, mix(BG, MUTED, 0.55), 0.12), lit = mix(mix(ACCENT, TEXT, 0.28), ACCENT, 0.42)
    let pa = p == .paused, ap = p == .approval
    let d: Double = pa ? 2 : 0, tilt: Double = ap ? 6 : (pa ? -2 : 0)
    b.ell(23, 48.4, 19, 2, alpha(K, 24))
    // mossy base, grass blade, baby mushroom
    b.path("M3.4 46 Q 2.6 39.4 5.2 36.4 Q 4.6 40.6 6 46 Z", lit)
    b.path("M5.6 46 Q 6.4 41.4 9.2 39.6 Q 7.6 43 8 46 Z", mid)
    b.box(39.2, 41, 2.6, 5, 1.2, stem, outline)
    b.path("M36.6 41.6 C 36.6 37.4, 44.4 37.4, 44.4 41.6 Z", red, outline)
    b.ell(39.2, 39.6, 0.8, 0.6, spot)
    b.ell(41.8, 40.4, 0.6, 0.5, spot)
    b.puffs([(8, 46, 2.6), (12.6, 46.6, 2.8), (18, 47, 2.4), (28, 47, 2.4), (33.6, 46.6, 2.8), (38.4, 46.4, 2.2)], mid, mix(mid, BG, 0.35))
    b.ell(12, 45.2, 1.6, 0.9, lit)
    b.ell(33.4, 45.2, 1.6, 0.9, lit)
    b.group {
        // stem body with face
        b.path("M14 25 C 11.4 33, 11 41, 14.6 45.6 Q 16 46.8 18.4 46.8 L 27.6 46.8 Q 30 46.8 31.4 45.6 C 35 41, 34.6 33, 32 25 Z", stem, outline)
        b.path("M29.6 28 C 31.6 34, 31.8 40, 29.4 45", nil, alpha(stemSh, 70), 2.2)
        b.path("M12.4 36 Q 8.6 37 9 40.4 Q 11.6 41 12.6 39", stem, outline)
        b.path("M33.6 36 Q 37.4 37 37 40.4 Q 34.4 41 33.4 39", stem, outline)
        b.cuteEye(18.6, 34.6, 2.8, 3.3, dark, p)
        b.cuteEye(27.4, 34.6, 2.8, 3.3, dark, p)
        b.ell(15, 39, 2.2, 1.3, alpha(DANGER, 40))
        b.ell(31, 39, 2.2, 1.3, alpha(DANGER, 40))
        if pa { b.path("M21.2 41.2 Q 23 40 24.8 41.2", nil, dark, 1.1) }
        else { b.path("M20.8 39.6 Q 23 42 25.2 39.6", nil, dark, 1.2) }
        // cap (gills, skirt, dome, spots, sheen) tilts and sags
        b.group(CGAffineTransform(translationX: 0, y: d).concatenatingRotation(tilt, 23, 22)) {
            b.path("M13.2 26 Q 15 30.4 17 28.4 Q 19 31 21 28.6 Q 23 31.2 25 28.6 Q 27 31 29 28.4 Q 31 30.4 32.8 26 Z", mix(stem, TEXT, 0.2), outline)
            b.ell(23, 24.6, 18.4, 3.2, gill, outline)
            for x in stride(from: 8.0, through: 38.0, by: 3.0) {
                b.path("M\(x) 23.8 L \(23 + (x - 23) * 0.55) 26.2", nil, alpha(mix(gill, BG, 0.4), 70), 0.6)
            }
            b.path("M2.6 23.6 C 1.6 9.6, 12 2.6, 23 2.6 C 34 2.6, 44.4 9.6, 43.4 23.6 Q 43 25.2, 40.4 24.4 Q 23 21.2, 5.6 24.4 Q 3 25.2, 2.6 23.6 Z", red, outline)
            b.path("M5 22.6 Q 23 19.4 41 22.6", nil, alpha(redDk, 80), 2)
            b.path("M8.6 12.4 Q 12.6 6.6 19.4 5.4", nil, alpha(redHi, 75), 2.2)
            b.ell(11, 9.4, 1, 0.8, alpha(W, 55))
            let spots: [(Double, Double, Double, Double)] = [(15.2, 9.6, 3.2, 2.4), (26.6, 6.6, 2.6, 1.9), (34.8, 12.4, 3.4, 2.6), (8.4, 17.4, 2.2, 1.9),
                                                             (22, 15.2, 2.4, 2), (38.8, 19.6, 1.6, 1.3), (29, 19.4, 1.5, 1.2), (14.6, 20.6, 1.4, 1.1)]
            for (x, y, rx, ry) in spots {
                b.ell(x + 0.3, y + 0.5, rx, ry, spotSh)
                b.ell(x, y, rx, ry, spot)
                b.ell(x - rx * 0.3, y - ry * 0.35, rx * 0.35, ry * 0.3, alpha(W, 60))
            }
        }
    }
}

private extension CGAffineTransform {
    /// SVG `<this> rotate(deg cx cy)`: the rotation applies first, then this transform.
    func concatenatingRotation(_ degrees: Double, _ cx: Double, _ cy: Double) -> CGAffineTransform {
        artRotate(degrees, cx, cy).concatenating(self)
    }
}

// MARK: - Bloom v2: potted daisy

private func bloom(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, BORDER = r.BORDER, MUTED = r.MUTED
    let petal = mix(TEXT, WARNING, 0.04), petalB = mix(petal, MUTED, 0.22), tip = alpha(mix(DANGER, TEXT, 0.55), 28), pOut = alpha(mix(BORDER, MUTED, 0.4), 70)
    let gold = mix(WARNING, TEXT, 0.12), goldDk = mix(WARNING, DANGER, 0.25), dark = mix(BG, MUTED, 0.08)
    let deep = r.deep, mid = r.mid, lit = r.lit, stemc = mix(ACCENT, BG, 0.22)
    let clay = mix(mix(DANGER, WARNING, 0.55), MUTED, 0.3), clayDk = mix(clay, BG, 0.3), outline = mix(BORDER, WARNING, 0.3)
    let pa = p == .paused, ap = p == .approval
    let cx = 23.0, cy: Double = 16 + (pa ? 1.5 : 0), tilt: Double = ap ? 8 : (pa ? -6 : 0)
    b.ell(23, 48.4, 13, 2, alpha(K, 24))
    // stem + leaf arms
    b.path("M23 \(cy + 8) Q 21 32 23 41", nil, stemc, 2.2)
    b.path("M22.2 34 C 17 30.4, 11.6 31.4, 9.4 34.2 C 13 37, 18.6 37, 22.2 34 Z", lit, mix(lit, BG, 0.35))
    b.path("M21.6 34 Q 16 33.4 11 34.2", nil, alpha(deep, 70), 0.7)
    if ap { b.path("M23.6 31.6 C 26.4 26, 32.4 23.4, 36 24.8 C 35 29, 29.6 32.4, 23.6 31.6 Z", mid, mix(mid, BG, 0.35)) }
    else { b.path("M23.6 32 C 28.6 28.4, 34 29.6, 36.2 32.4 C 32.6 35.2, 27 35, 23.6 32 Z", mid, mix(mid, BG, 0.35)) }
    // clay pot with moss on the rim
    b.path("M13.4 42.4 L 32.6 42.4 L 30.6 48 Q 30.2 48.8 29.2 48.8 L 16.8 48.8 Q 15.8 48.8 15.4 48 Z", clay, outline)
    b.path("M17 44.6 L 29 44.6", nil, alpha(clayDk, 60), 0.8)
    b.box(12, 39.6, 22, 4, 1.6, mix(clay, TEXT, 0.12), outline)
    b.puffs([(14.6, 39.6, 1.8), (18, 39, 2), (21.8, 39.4, 1.6), (26, 39, 2), (29.6, 39.4, 1.8), (32, 40, 1.3)], mid, mix(mid, BG, 0.35))
    b.ell(18, 38.4, 1.1, 0.6, lit)
    b.ell(26, 38.4, 1.1, 0.6, lit)
    b.path("M15.6 41.2 L 15.8 42.8 Q 16.1 43.4 16.4 42.8 L 16.6 41.2 Z", mid)
    b.path("M28 41 L 28.2 43.2 Q 28.5 43.8 28.8 43.2 L 29 41 Z", mid)
    // flower head
    b.group(artRotate(tilt, cx, cy + 8)) {
        b.group(part: .bloomPetals, origin: (cx, cy)) {
            let n = 13
            let len0: Double = pa ? 7.6 : 8.6
            let layers: [(Double, ArtColor, Double)] = [(Double.pi / Double(n), petalB, len0 - 0.6), (0, petal, len0)]
            for (off, col, len) in layers {
                for i in 0..<n {
                    let a = off + (2 * Double.pi / Double(n)) * Double(i)
                    let droop = pa ? max(0, sin(a)) * 2.4 : 0
                    let px = round2(cx + cos(a) * (len + 2.6)), py = round2(cy + sin(a) * (len + 2.6) + droop)
                    let deg = ((a * 180 / Double.pi + 90) * 10).rounded() / 10
                    b.group(artRotate(deg, px, py)) {
                        b.ell(px, py, 2.5, len * 0.72, col, pOut)
                        b.ell(px, py - len * 0.5, 1.5, 1.4, tip)
                    }
                }
            }
        }
        b.ell(cx, cy + 1.2, 9.4, 9, alpha(K, 18))
        b.ell(cx, cy, 9.4, 9, goldDk, outline)
        b.ell(cx, cy - 0.4, 8.4, 8, gold)
        for i in 0..<16 {
            let a = (2 * Double.pi / 16) * Double(i)
            b.ell(round2(cx + cos(a) * 7.2), round2(cy + sin(a) * 6.8), 0.55, 0.55, alpha(goldDk, 55))
        }
        b.ell(cx - 3.6, cy - 4.4, 2.4, 1.2, alpha(W, 45))
        b.cuteEye(cx - 3.4, cy - 0.4, 2.2, 2.6, dark, p)
        b.cuteEye(cx + 3.4, cy - 0.4, 2.2, 2.6, dark, p)
        b.ell(cx - 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45))
        b.ell(cx + 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45))
        if pa { b.path("M\(cx - 1.6) \(cy + 4.4) Q \(cx) \(cy + 3.4) \(cx + 1.6) \(cy + 4.4)", nil, dark, 1) }
        else { b.path("M\(cx - 1.8) \(cy + 3.2) Q \(cx) \(cy + 5.2) \(cx + 1.8) \(cy + 3.2)", nil, dark, 1.1) }
    }
}

// MARK: - Bolt v3: tool-handed robot

private func bolt(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, BORDER = r.BORDER, MUTED = r.MUTED
    let body = mix(mix(WARNING, DANGER, 0.12), MUTED, 0.38), bodyDark = mix(body, BG, 0.3), outline = mix(BORDER, WARNING, 0.2)
    let metal = mix(MUTED, TEXT, 0.32), steel = mix(MUTED, TEXT, 0.5), dark = mix(MUTED, BG, 0.35), lens = mix(BG, MUTED, 0.05)
    let shadow = alpha(K, 16)
    let ap = p == .approval, pa = p == .paused
    let dy: Double = pa ? 2.5 : 0
    b.ell(23, 48.3, 19, 2, alpha(K, 24))
    for x0 in [3.0, 25.0] {
        b.box(x0, 38, 18, 9.5, 4.75, dark, outline)
        b.box(x0 + 2, 39.3, 14, 1.4, 0.7, alpha(TEXT, 10))
        for k in 0..<3 {
            let wx = x0 + 4.5 + Double(k) * 4.5
            b.ell(wx, 43.2, 2.1, 2.1, metal)
            b.ell(wx, 43.2, 0.8, 0.8, dark)
        }
    }
    // left arm + wrench (open-end head pointing up)
    b.box(3.5, 29, 6, 3.6, 1.8, metal, outline)
    b.ell(4, 30.8, 2.4, 2.4, dark)
    b.group(part: .toolL, origin: (4, 31)) {
        b.box(2.6, 19, 2.8, 12.5, 1.4, steel, outline)
        b.box(3.2, 21, 1.6, 8, 0.8, alpha(BG, 18))
        b.ell(4, 17.6, 3.6, 2.8, steel, outline)
        b.box(0.3, 12.4, 2.6, 5.6, 1.3, steel, outline)
        b.box(5.1, 12.4, 2.6, 5.6, 1.3, steel, outline)
        b.ell(4, 17.6, 1.6, 1.2, steel)
    }
    // right arm + screwdriver (accent handle with grip lines)
    b.box(36.5, 29, 6, 3.6, 1.8, metal, outline)
    b.ell(42, 30.8, 2.4, 2.4, dark)
    b.group(part: .toolR, origin: (42, 31)) {
        b.box(40.3, 21.5, 3.4, 9, 1.7, ACCENT, mix(BG, ACCENT, 0.4))
        b.box(41, 23, 0.7, 6, 0.35, alpha(BG, 30))
        b.box(42.3, 23, 0.7, 6, 0.35, alpha(BG, 30))
        b.box(41.45, 14, 1.1, 8, 0.5, steel)
        b.box(41, 12.8, 2, 1.8, 0.5, steel)
    }
    // body
    b.box(8, 25.5, 30, 15, 3, shadow)
    b.box(8, 23.5, 30, 15, 3, body, outline)
    b.box(9.5, 24.6, 27, 1.6, 0.8, alpha(TEXT, 22))
    b.box(11, 27, 12, 9, 1.6, bodyDark)
    b.box(12.5, 28.5, 9, 2.6, 1, mix(BG, ACCENT, 0.12))
    b.box(13, 29.1, ap ? 3 : 6.5, 1.4, 0.7, ap ? WARNING : ACCENT)
    b.box(12.5, 32.6, 2.4, 2.4, 1.2, WARNING)
    b.box(16, 32.6, 2.4, 2.4, 1.2, mix(DANGER, BG, 0.2))
    b.box(19.5, 32.6, 2.4, 2.4, 1.2, metal)
    b.ell(31, 29.5, 2.6, 2.6, mix(DANGER, BG, 0.15), bodyDark)
    b.box(26.5, 33.5, 9, 1.2, 0.6, bodyDark)
    b.box(26.5, 35.4, 9, 1.2, 0.6, bodyDark)
    // neck
    b.box(21.5, 15.5 + dy, 3, 9 - dy, 1.5, metal, outline)
    b.ell(23, 23.6, 3.4, 1.4, dark)
    // eyes: round housings, big glossy lenses, brow plates; gentle outward tilt (more when it needs you)
    let tilt: Double = ap ? 9 : 4
    func eyeAt(_ cx: Double, _ rot: Double, _ side: Double) {
        let cy = 11 + dy
        b.group(artRotate(rot, cx, cy)) {
            b.box(cx - 7, cy - 6.4, 14, 13, 6.5, metal, outline)
            b.box(cx - 5.6, cy - 5.4, 11.2, 1.4, 0.7, alpha(TEXT, 30))
            b.ell(cx, cy + 0.6, 5.2, 5, mix(metal, BG, 0.35))
            if pa {
                b.ell(cx, cy + 0.6, 4.5, 4.3, lens)
                b.box(cx - 5.4, cy - 4.8, 10.8, 5.8, 2.6, metal)
                b.path("M\(cx - 4) \(cy + 1.6) Q \(cx) \(cy + 3.4) \(cx + 4) \(cy + 1.6)", nil, steel, 1.1)
            } else {
                let g: Double = ap ? 0.9 : 0
                b.ell(cx, cy + 0.6, 4.5, 4.3, lens)
                b.ell(cx + g, cy + 0.9, 2.4, 2.3, alpha(ACCENT, 28))
                b.ell(cx + g, cy + 1, 1.5, 1.4, lens)
                b.ell(cx - 1.6 + g, cy - 1.1, 1.7, 1.5, TEXT)
                b.ell(cx + 1.9 + g, cy + 2.6, 0.7, 0.6, alpha(TEXT, 80))
            }
            // brow plate: inner end slightly lower = curious/earnest look
            let bi: Double = side < 0 ? 1 : -1
            let y1 = cy - 5.3 + (bi > 0 ? 0 : 1), y2 = cy - 5.3 + (bi > 0 ? 1 : 0)
            b.path("M\(cx - 4.6) \(y1) L \(cx + 4.6) \(y2)", nil, mix(metal, BG, 0.5), 2)
        }
    }
    b.box(19.5, 10 + dy, 7, 3, 1.5, dark)
    eyeAt(14.2, -tilt, -1)
    eyeAt(31.8, tilt, 1)
}

// MARK: - Leo v3: majestic lion cub

private func leo(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, WARNING = r.WARNING, DANGER = r.DANGER, MUTED = r.MUTED
    let pa = p == .paused, ap = p == .approval
    let fur = mix(WARNING, TEXT, 0.38), furDk = mix(fur, mix(WARNING, DANGER, 0.45), 0.42), cream = mix(TEXT, WARNING, 0.1)
    let mane = mix(mix(WARNING, DANGER, 0.45), BG, 0.22), maneMid = mix(mix(WARNING, DANGER, 0.3), BG, 0.04)
    let outline = mix(mane, BG, 0.45), dark = mix(BG, MUTED, 0.06), nose = mix(mix(DANGER, WARNING, 0.2), BG, 0.38), pink = alpha(mix(DANGER, TEXT, 0.45), 65)
    func E(_ a: Double, _ k: Double, _ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double) -> Pt {
        (round2(cx + cos(a) * rx * k), round2(cy + sin(a) * ry * k))
    }
    func locks(_ n: Int, _ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ swirl: Double, _ w: Double, _ f: ArtColor, _ k0: Double, _ st: ArtColor?) {
        for i in 0..<n {
            let a = -Double.pi / 2 + (Double.pi * 2 / Double(n)) * Double(i)
            let b1 = E(a - w, k0, cx, cy, rx, ry), b2 = E(a + w, k0, cx, cy, rx, ry), tip = E(a + swirl, 1, cx, cy, rx, ry)
            let c1 = E(a - w * 0.5 + swirl * 0.2, 0.98, cx, cy, rx, ry), c2 = E(a + w * 1.1, 0.84, cx, cy, rx, ry)
            b.path("M\(b1.0) \(b1.1) Q \(c1.0) \(c1.1) \(tip.0) \(tip.1) Q \(c2.0) \(c2.1) \(b2.0) \(b2.1) Z", f, st, 0.7)
        }
    }
    b.ell(23, 48.4, 17, 2, alpha(K, 28))
    // tail curling up behind
    b.group(part: .wag, origin: (33, 43)) {
        b.path("M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6", nil, outline, 3)
        b.path("M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6", nil, fur, 1.8)
        locks(7, 44.4, 30.2, 2.6, 2.6, 0.5, 0.45, mane, 0.2, outline)
        b.ell(44.4, 30.2, 1.5, 1.5, mane)
    }
    // haunches, torso, chest, front legs, paws
    b.ell(12.6, 42.4, 5.8, 5, fur, outline)
    b.ell(33.4, 42.4, 5.8, 5, fur, outline)
    b.ell(11, 46.2, 3, 1.6, fur, outline)
    b.ell(35, 46.2, 3, 1.6, fur, outline)
    b.path("M14.4 28 C 13 34, 13.2 41, 15.4 46.4 L 30.6 46.4 C 32.8 41, 33 34, 31.6 28 Z", fur, outline)
    b.path("M18.6 30 C 19 33.4, 20.4 35.6, 23 36.2 C 25.6 35.6, 27 33.4, 27.4 30 Z", cream)
    b.path("M29.6 31 C 30.8 35, 30.8 40, 29.6 44.6", nil, alpha(furDk, 65), 1.6)
    b.box(16.4, 35.6, 5, 10.8, 2.5, fur, outline)
    b.box(24.6, 35.6, 5, 10.8, 2.5, fur, outline)
    b.path("M17.6 37 L 17.6 44", nil, alpha(W, 18), 1)
    b.path("M28.4 37 L 28.4 44", nil, alpha(furDk, 50), 1)
    b.ell(18.9, 46.2, 3.5, 2.1, cream, outline)
    b.ell(27.1, 46.2, 3.5, 2.1, cream, outline)
    b.path("M17.8 45.2 L 17.8 47.2 M20 45.2 L 20 47.2 M26 45.2 L 26 47.2 M28.2 45.2 L 28.2 47.2", nil, alpha(outline, 70), 0.5)
    // head + mane: translate(0 lift) rotate(tilt 23 28)
    let lift: Double = ap ? -1 : (pa ? 1.6 : 0), tilt: Double = ap ? -5 : (pa ? 4 : 0)
    b.group(CGAffineTransform(translationX: 0, y: lift).concatenatingRotation(tilt, 23, 28)) {
        b.ell(23, 21.4, 12.6, 13.6, mane)
        locks(18, 23, 21.6, 14.6, 15.8, 0.22, 0.3, mane, 0.6, outline)
        locks(15, 23, 21, 12, 13, -0.2, 0.34, maneMid, 0.55, nil)
        locks(14, 23, 20.6, 10.4, 11.2, 0.18, 0.3, mix(maneMid, WARNING, 0.28), 0.6, nil)
        for i in 0..<15 {
            let a = -Double.pi / 2 + (Double.pi * 2 / 15) * Double(i) + 0.1
            let q = E(a, 0.78, 23, 21, 12, 13), rr = E(a - 0.14, 0.98, 23, 21, 12, 13)
            b.path("M\(q.0) \(q.1) L \(rr.0) \(rr.1)", nil, alpha(mane, 60), 0.6)
        }
        let strands: [(Double, Double, Double, Double)] = [(14.6, 26, 16.6, 30.6), (31.4, 26, 29.4, 30.6), (19.6, 30.4, 21, 33.6), (26.4, 30.4, 25, 33.6)]
        for (x1, y1, x2, y2) in strands {
            let qx = (x1 + x2) / 2 + (x1 < 23 ? -1 : 1), qy = (y1 + y2) / 2
            b.path("M\(x1) \(y1) Q \(qx) \(qy) \(x2) \(y2)", nil, alpha(mane, 80), 0.7)
        }
        // ears
        for (x, dir) in [(16.0, -1.0), (30.0, 1.0)] {
            b.group(artRotate(pa ? dir * 32 : 0, x, 14)) {
                b.ell(x, 12.2, 2.4, 2.2, fur, outline)
                b.ell(x, 12.5, 1.3, 1.2, pink)
            }
        }
        // face
        b.path("M23 11.6 C 28.6 11.6, 31.4 15.2, 31.2 19.6 C 31 24.4, 27.4 27.6, 23 27.8 C 18.6 27.6, 15 24.4, 14.8 19.6 C 14.6 15.2, 17.4 11.6, 23 11.6 Z", fur, outline)
        b.path("M21 11.8 Q 23 14.8 25 11.8 Q 24.4 15.6 23 16.4 Q 21.6 15.6 21 11.8 Z", alpha(furDk, 55))
        b.ell(18.4, 14.6, 2, 0.8, alpha(W, 22))
        b.path("M17.4 16.2 L 20.6 16.8", nil, furDk, 0.9)
        b.path("M25.4 16.8 L 28.6 16.2", nil, furDk, 0.9)
        let gaze: Double = ap ? -0.5 : 0
        b.cuteEye(19.6, 19.2, 2.3, 2.7, dark, p, gaze)
        b.cuteEye(26.4, 19.2, 2.3, 2.7, dark, p, gaze)
        b.ell(16.6, 23, 1.9, 1, alpha(DANGER, 34))
        b.ell(29.4, 23, 1.9, 1, alpha(DANGER, 34))
        b.ell(21.1, 23.8, 2.5, 2, cream)
        b.ell(24.9, 23.8, 2.5, 2, cream)
        b.ell(23, 25.6, 2.3, 1.5, cream)
        for (x, y) in [(20.2, 23.6), (21, 24.8), (25.8, 23.6), (25, 24.8)] { b.ell(x, y, 0.26, 0.26, alpha(outline, 80)) }
        b.path("M21 21.4 Q 23 20.6 25 21.4 Q 24.4 23.4 23 23.6 Q 21.6 23.4 21 21.4 Z", nose)
        b.ell(22.4, 21.6, 0.6, 0.3, alpha(W, 45))
        if pa { b.path("M21.6 25.8 Q 23 25.2 24.4 25.8", nil, dark, 0.8) }
        else { b.path("M23 23.6 L 23 24.6 M21.4 24.8 Q 22.2 25.8 23 24.6 Q 23.8 25.8 24.6 24.8", nil, dark, 0.75) }
    }
}

// MARK: - Pup v3: bichon-poo

private func pup(_ b: ArtBuilder, _ p: CompanionPose) {
    let r = Roles(b.pal)
    let BG = r.BG, TEXT = r.TEXT, ACCENT = r.ACCENT, WARNING = r.WARNING, DANGER = r.DANGER, MUTED = r.MUTED
    let cream = mix(TEXT, WARNING, 0.07), apricot = mix(mix(WARNING, TEXT, 0.52), MUTED, 0.12), earc = mix(cream, apricot, 0.78)
    let outline = mix(MUTED, WARNING, 0.18), dark = mix(BG, MUTED, 0.06)
    let d: Double = p == .paused ? 1 : 0
    b.ell(23, 47.6, 14, 2, alpha(K, 24))
    // plume tail curled up over the back (behind everything), wags
    b.group(part: .wag, origin: (33, 40)) {
        b.puffs([(35, 39, 3.8), (39.6, 36, 4.2), (42.6, 31.4, 4), (42.4, 26.2, 3.5), (39.8, 23.2, 2.8)], apricot, outline)
        b.ell(43, 30, 1.5, 3.4, alpha(W, 24))
    }
    // body: apricot back with a cream chest and legs
    b.puffs([(23, 40.5, 9), (13.5, 39.5, 4), (16.5, 35.5, 4), (23, 34.5, 4.5), (29.5, 35.5, 4), (32.5, 39.5, 4), (15, 43.6, 3.6), (31, 43.6, 3.6), (23, 44.5, 4)],
            apricot, outline)
    b.ell(23, 41.5, 7.5, 6.8, cream)
    b.ell(17.5, 45.2, 4, 3, cream)
    b.ell(28.5, 45.2, 4, 3, cream)
    b.ell(17.5, 47.2, 3.4, 1.8, mix(cream, MUTED, 0.25))
    b.ell(28.5, 47.2, 3.4, 1.8, mix(cream, MUTED, 0.25))
    b.box(15, 36.4, 16, 2.6, 1.3, ACCENT)
    b.ell(23, 40.2, 1.8, 1.8, WARNING, mix(BG, WARNING, 0.5))
    // small, high-set fluffy ears with apricot tips (under the head)
    let earL: [(Double, Double, Double)] = [(9.6, 11.5 + d, 4.4), (6.6, 15.5 + d, 4.2), (7.4, 20.2 + d, 3.4)]
    b.puffs(earL + earL.map { (46 - $0.0, $0.1, $0.2) }, earc, outline)
    b.ell(6, 15.8 + d, 2, 2.6, alpha(apricot, 70))
    b.ell(40, 15.8 + d, 2, 2.6, alpha(apricot, 70))
    // rounder head, softer scallops
    b.puffs([(23, 20, 12.6), (16, 10.6, 5.2), (23, 8.6, 5.6), (30, 10.6, 5.2), (12.2, 17, 5), (33.8, 17, 5), (13.6, 25, 5), (32.4, 25, 5),
             (17.2, 29.2, 5), (28.8, 29.2, 5), (23, 30, 6)], cream, outline)
    b.ell(18.5, 8.6, 2.6, 1.3, alpha(W, 35))
    b.ell(25.5, 6.8, 2.2, 1.1, alpha(W, 30))
    // soft apricot tear-stain tint around the eyes, and a light apricot mustache under the nose
    b.ell(16.4, 21.4, 3.8, 3.4, alpha(apricot, 38))
    b.ell(29.6, 21.4, 3.8, 3.4, alpha(apricot, 38))
    b.ell(20.2, 29.2, 3.6, 2.6, alpha(apricot, 30))
    b.ell(25.8, 29.2, 3.6, 2.6, alpha(apricot, 30))
    b.cuteEye(16.4, 20.6, 2.6, 2.9, dark, p, 0.8)
    b.cuteEye(29.6, 20.6, 2.6, 2.9, dark, p, 0.8)
    b.ell(11.8, 25.6, 2.2, 1.3, alpha(DANGER, 30))
    b.ell(34.2, 25.6, 2.2, 1.3, alpha(DANGER, 30))
    b.ell(23, 26.2, 3.3, 2.6, dark)
    b.ell(22, 25.4, 1, 0.6, alpha(TEXT, 75))
    b.path("M21.2 29.6 Q 23 31 24.8 29.6", nil, mix(dark, apricot, 0.35), 0.9)
}
