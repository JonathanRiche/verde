import SwiftUI

/// One node branching to two while a chat's linked chats work, the same drawing as the other clients
/// (a 13 pt box). `label` is the core's words ("Orchestrating: 2 chats working"); empty draws nothing.
/// The row it sits in reads the label out, so the drawing itself is hidden from VoiceOver.
struct OrchestratingMark: View {
    let label: String

    var body: some View {
        if !label.isEmpty {
            ZStack {
                OrchestratingLines().stroke(VerdeTheme.accent, lineWidth: 1.1)
                OrchestratingNodes().fill(VerdeTheme.accent)
            }
            .frame(width: 13, height: 13)
            .accessibilityHidden(true)
        }
    }
}

struct OrchestratingNodes: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 13
        var path = Path()
        for center in [CGPoint(x: 2, y: 6.5), CGPoint(x: 11, y: 2), CGPoint(x: 11, y: 11)] {
            path.addEllipse(in: CGRect(x: rect.minX + (center.x - 2) * unit, y: rect.minY + (center.y - 2) * unit,
                                       width: 4 * unit, height: 4 * unit))
        }
        return path
    }
}

struct OrchestratingLines: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 13
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit) }
        var path = Path()
        path.move(to: point(3.5, 6.5))
        path.addLine(to: point(6.5, 6.5))
        path.move(to: point(9.5, 2))
        path.addLine(to: point(6.5, 2))
        path.addLine(to: point(6.5, 11))
        path.addLine(to: point(9.5, 11))
        return path
    }
}
