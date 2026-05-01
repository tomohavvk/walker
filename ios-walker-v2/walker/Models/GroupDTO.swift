import Foundation

struct GroupDTO: Codable, Identifiable, Hashable {
    var id: String
    var ownerUserId: String
    var name: String
    var isJoined: Bool
    var isPublic: Bool
    var publicId: String?
    var description: String?
    var createdAt: String
    var updatedAt: String
    var lastMessageAt: String?
    var lastMessagePreview: String?
    var lastMessageAuthorUserId: String?
    var lastMessageAuthorName: String?
    var unreadCount: Int?

    var updatedAtDate: Date? { ISO8601.parse(updatedAt) }
    var lastMessageAtDate: Date? { lastMessageAt.flatMap(ISO8601.parse) }

    /// Sort key — newest activity first; falls back to `updatedAt` then `.distantPast`.
    var activityDate: Date {
        lastMessageAtDate ?? updatedAtDate ?? .distantPast
    }

    /// Highest timestamp the server could have stamped onto this row.
    /// Used to compute the `since` cursor for delta sync — we pick the
    /// MAX of (updated_at, last_message_at) across the whole cached list.
    var syncWatermark: Date {
        max(updatedAtDate ?? .distantPast, lastMessageAtDate ?? .distantPast)
    }
}

/// Shared ISO8601 parser that accepts both fractional-seconds and
/// plain forms — Go's default time.Time JSON emits RFC3339Nano, which
/// trims trailing zeros and can produce 0–9 fractional digits (PG
/// TIMESTAMP gives 6, time.Now() up to 9). `ISO8601DateFormatter` with
/// `.withFractionalSeconds` strictly expects exactly 3 digits, so we
/// normalize anything else down to millisecond precision before falling
/// through. Without this, `last_message_at` strings like
/// `"2026-04-16T12:34:56.123456Z"` silently parse as nil and the groups
/// list fails to sort by activity.
enum ISO8601 {
    private static let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static func parse(_ s: String) -> Date? {
        if let d = withFractional.date(from: s) { return d }
        if let d = plain.date(from: s) { return d }
        if let normalized = normalizeFractional(s) {
            return withFractional.date(from: normalized)
                ?? plain.date(from: normalized)
        }
        return nil
    }

    /// Truncate/pad the fractional-seconds run after the first '.' to
    /// exactly 3 digits. Returns nil if the input has no fractional
    /// component (caller already tried `plain` in that case).
    private static func normalizeFractional(_ s: String) -> String? {
        guard let dot = s.firstIndex(of: ".") else { return nil }
        let afterDot = s.index(after: dot)
        var end = afterDot
        while end < s.endIndex, s[end].isNumber {
            end = s.index(after: end)
        }
        let digits = s[afterDot..<end]
        if digits.isEmpty { return nil }
        let padded: String
        if digits.count >= 3 {
            padded = String(digits.prefix(3))
        } else {
            padded = digits + String(repeating: "0", count: 3 - digits.count)
        }
        return s.replacingCharacters(in: afterDot..<end, with: padded)
    }
}
