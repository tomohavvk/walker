import SwiftUI

enum Theme {
    // Backgrounds
    static let background = Color(red: 0.1, green: 0.13, blue: 0.19)        // Dark navy
    static let backgroundSecondary = Color(red: 0.13, green: 0.17, blue: 0.24) // Slightly lighter navy
    static let backgroundInput = Color(red: 0.16, green: 0.20, blue: 0.28)  // Input fields
    static let sheetBackground = Color(red: 0.1, green: 0.13, blue: 0.19)

    // Message bubbles
    static let bubbleOutgoing = Color(red: 0.16, green: 0.38, blue: 0.32)   // Green tint (Telegram-like)
    static let bubbleIncoming = Color(red: 0.16, green: 0.20, blue: 0.28)   // Dark blue-gray

    // Text
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0.6, green: 0.65, blue: 0.72)
    static let textAccent = Color(red: 0.42, green: 0.75, blue: 0.95)       // Light blue accent

    // Accent / interactive
    static let accent = Color(red: 0.42, green: 0.75, blue: 0.95)           // Telegram blue
    static let accentGreen = Color(red: 0.35, green: 0.78, blue: 0.55)      // Green for positive states
    static let destructive = Color(red: 0.9, green: 0.35, blue: 0.35)

    // Separator
    static let separator = Color.white.opacity(0.08)

    // Row / card
    static let rowBackground = Color(red: 0.13, green: 0.17, blue: 0.24)
    static let rowHighlight = Color(red: 0.16, green: 0.20, blue: 0.28)

    // Group icon
    static let groupIcon = Color(red: 0.42, green: 0.75, blue: 0.95)
    static let groupIconBackground = Color(red: 0.2, green: 0.30, blue: 0.42)
}
