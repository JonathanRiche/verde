import Foundation

/*
 * The companion art's value types, shared by the app and the notification service extension (which
 * draws sender avatars). In the app `CompanionLook`, `CompanionShape` and `CompanionKeyRole` are the
 * core's generated enums (App/CoreModels.swift); the extension has no core models, so it gets
 * mirrors of them here under `VERDE_NSE`. Keep the mirrors in step with CoreModels.swift;
 * the look and shape switches in CompanionLooks.swift stop the build when they differ.
 */

#if VERDE_NSE
enum CompanionLook: String, Codable { case cubby, sprout, moss, wren, cap, bloom, bolt, leo, pup }
enum CompanionShape: String, Codable {
    case cube, circle, blob, square, sparkle, clover, heart, flower, drop, pill, triangle, house, cog, hexagon
}
enum CompanionKeyRole: String, Codable { case accent, warning, danger }
#endif

extension CompanionLook {
    /// An unknown look from a newer peer draws as Cubby.
    init(wire: String) { self = CompanionLook(rawValue: wire) ?? .cubby }
    /// The theme role a pinned `#rrggbb` color replaces: the one the look is mostly painted from.
    var keyRole: CompanionKeyRole {
        switch self {
        case .cubby, .sprout, .moss, .wren: return .accent
        case .cap: return .danger
        case .bloom, .bolt, .leo, .pup: return .warning
        }
    }
}

/// Cubby's shapes (Cubby look only).
typealias CubbyShape = CompanionShape

extension CompanionShape {
    /// An unknown shape draws as the cube.
    init(wire: String) { self = CompanionShape(rawValue: wire) ?? .cube }
}

/// `auto` follows the theme (default), `original` pins Verde Legacy's palette, a hex pins the look's key color.
enum CompanionColorChoice: Hashable {
    case auto, original, hex(String)

    /// Unknown or malformed values render as `auto`; hex is normalized to lowercase `#rrggbb`.
    init(wire: String) {
        let value = wire.trimmingCharacters(in: .whitespaces).lowercased()
        if value == "original" { self = .original; return }
        if value.count == 7, value.first == "#", value.dropFirst().allSatisfy({ $0.isHexDigit }) { self = .hex(value); return }
        self = .auto
    }
    var wire: String {
        switch self {
        case .auto: return "auto"
        case .original: return "original"
        case .hex(let value): return value
        }
    }
    /// What actually renders: with theme matching off, `auto` uses the original palette.
    func effective(matchTheme: Bool) -> CompanionColorChoice { self == .auto && !matchTheme ? .original : self }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .original: return "Original"
        case .hex(let value): return value
        }
    }
}

/// The six avatar states, and the art pose each draws (contract §3).
enum CompanionAvatarState: String, CaseIterable {
    case idle, thinking, working, waiting, blocked, done
    var pose: CompanionPose {
        switch self {
        case .waiting: return .approval
        case .blocked: return .paused
        default: return .idle
        }
    }
    var label: String {
        switch self {
        case .idle: return "Ready"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .waiting: return "Needs you"
        case .blocked: return "Paused"
        case .done: return "Done"
        }
    }
}

/// The art's three poses.
enum CompanionPose: Hashable { case idle, approval, paused }

/// What the avatar draws: the look, Cubby's shape and the color choice.
struct CompanionAppearance: Hashable {
    var look: CompanionLook = .cubby
    var shape: CubbyShape = .cube
    var color: CompanionColorChoice = .auto
    /// Shape only matters for Cubby; other looks always draw their own body.
    var drawnShape: CubbyShape { look == .cubby ? shape : .cube }
}

