import SwiftUI

enum Tone {
    case healthy, caution, critical, neutral

    var foreground: Color {
        switch self {
        case .healthy: Color(red: 0.05, green: 0.45, blue: 0.40)
        case .caution: Color(red: 0.72, green: 0.40, blue: 0.04)
        case .critical: Color(red: 0.75, green: 0.16, blue: 0.14)
        case .neutral: .secondary
        }
    }

    var background: Color {
        switch self {
        case .healthy: Color(red: 0.87, green: 0.96, blue: 0.94)
        case .caution: Color(red: 1.00, green: 0.95, blue: 0.85)
        case .critical: Color(red: 0.99, green: 0.90, blue: 0.89)
        case .neutral: Color.primary.opacity(0.06)
        }
    }

    static let accentTeal = Color(red: 0.05, green: 0.45, blue: 0.40)
    static let canvas = Color(nsColor: .windowBackgroundColor)
}

struct StatusPill: View {
    let text: String
    var tone: Tone = .neutral

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone.foreground)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tone.background, in: Capsule())
    }
}

struct ClientBadge: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.primary.opacity(0.75))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat = 16
    var tint: Color? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint ?? Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}
