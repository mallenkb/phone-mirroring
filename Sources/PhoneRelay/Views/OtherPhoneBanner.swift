import SwiftUI

/// Shown in Phone Files when the list belongs to one phone and another is
/// connected. The files stay readable, but nothing can act on them.
struct OtherPhoneBanner: View {
    let listedName: String
    let connectedName: String
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(listed: listedName, connected: connectedName))
                    .font(.system(size: 13, weight: .semibold))
                Text("You switched to \(connectedName). Reload before you change anything.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button("Show files on \(Self.shortName(connectedName))", action: onReload)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.orange.opacity(0.45)))
        .padding(12)
        .accessibilityElement(children: .contain)
    }

    static func title(listed: String, connected: String) -> String {
        listed == connected
            ? "These files are on your other \(listed)"
            : "These files are on your \(listed)"
    }

    static func shortName(_ name: String) -> String {
        name.hasPrefix("Galaxy ") ? String(name.dropFirst("Galaxy ".count)) : name
    }
}
