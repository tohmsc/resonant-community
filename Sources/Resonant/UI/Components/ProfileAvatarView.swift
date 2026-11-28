import AppKit
import SwiftUI

struct ProfileAvatarView: View {
    let image: NSImage?
    let initials: String
    let size: CGFloat
    var showsBorder: Bool = true
    var tint: Color? = nil

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else if !initials.isEmpty {
                ZStack {
                    Circle()
                        .fill(tint.map { $0.opacity(0.16) } ?? SettingsPalette.accentFill)
                    Text(initials)
                        .font(.system(size: max(10, (size * 0.42).rounded()), weight: .semibold, design: .rounded))
                        .foregroundStyle(tint ?? SettingsPalette.infoText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            } else {
                ZStack {
                    Circle()
                        .fill(SettingsPalette.mutedCardBackground)
                    Image(systemName: "person.fill")
                        .font(.system(size: max(10, (size * 0.46).rounded()), weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            if showsBorder {
                Circle()
                    .stroke(SettingsPalette.border, lineWidth: 0.75)
            }
        }
        .accessibilityHidden(true)
    }
}
