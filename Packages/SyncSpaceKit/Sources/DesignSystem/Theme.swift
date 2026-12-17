import SwiftUI

/// Design tokens. Views reference these instead of literals, so a visual refresh is a one-file change.
public enum Theme {
    public enum Spacing {
        public static let xs: CGFloat = 4
        public static let s: CGFloat = 8
        public static let m: CGFloat = 12
        public static let l: CGFloat = 16
        public static let xl: CGFloat = 24
    }

    public enum Radius {
        public static let card: CGFloat = 12
        public static let pill: CGFloat = 999
    }

    public enum Palette {
        public static let accent = Color(hex: "#4F6BED")
        public static let warning = Color.orange
        public static let danger = Color.red
        public static let success = Color.green

        /// Project colour choices offered in the "new project" sheet.
        public static let projectColors: [String] = ["#4F6BED", "#14B8A6", "#F59E0B", "#EF4444", "#A855F7", "#10B981", "#EC4899", "#64748B"]
    }
}

public extension Color {
    /// `#RRGGBB` or `RRGGBB`. Falls back to the accent colour on malformed input rather than crashing.
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased()
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            self = Color(red: 0.31, green: 0.42, blue: 0.93)
            return
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

public extension View {
    /// Standard elevated surface used for board cards and list rows.
    func cardStyle(isHighlighted: Bool = false) -> some View {
        padding(Theme.Spacing.m)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(isHighlighted ? Theme.Palette.accent : Color.primary.opacity(0.06), lineWidth: isHighlighted ? 2 : 1)
            }
    }
}
