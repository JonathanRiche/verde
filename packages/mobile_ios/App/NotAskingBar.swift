import SwiftUI

/// Persistent line above the composer while covered actions run without asking for the rest of
/// this turn. Shown on limited devices as well; "Ask again" takes effect immediately.
struct NotAskingBar: View {
    let askAgain: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Not asking ·")
                .font(VerdeTheme.ui(13))
                .foregroundStyle(VerdeTheme.muted)
            Button(action: askAgain) {
                Text("Ask again")
                    .font(VerdeTheme.ui(13, bold: true))
                    .foregroundStyle(VerdeTheme.accent)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ask again")
            .accessibilityHint("Start asking before actions in this turn again.")
            .accessibilityIdentifier("not-asking-button")
            Spacer(minLength: 4)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.border))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .accessibilityIdentifier("not-asking-bar")
    }
}
