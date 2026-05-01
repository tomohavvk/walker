import XCTest

/// Builds an `XCUIApplication` pre-seeded with credentials from a
/// ``TestUser`` and pointed at an in-process ``MockWSServer`` on
/// localhost. The app's `WalkerApp.testSeedBootstrap()` picks the
/// `WALKER_*` env vars up when `WALKER_UITEST=1` is set, wipes every
/// per-user local cache, writes the provided creds to Keychain, and
/// goes straight into the authenticated UI — skipping AuthView. The
/// `WALKER_SERVER_HOST` / `WALKER_SERVER_PORT` pair is read by
/// `AppConfig` (DEBUG-only) to redirect the app's WS + HTTP traffic
/// at the mock server instead of the production endpoint.
///
/// Centralising the env-var contract here keeps the bridge between
/// Swift tests and the app binary stable; rename a key in one place
/// and the other surfaces immediately.
enum AppLauncher {
    /// Launch the app as `user`, routed to `mockPort` on 127.0.0.1.
    /// Test is responsible for the server lifecycle (start before
    /// calling this, stop in tearDown).
    @MainActor
    static func launch(
        as user: TestUser,
        mockPort: UInt16,
        groupMarkers: [String: GroupMarkerSeed] = [:],
        groupMessageCache: [String: [GroupCachedMessageSeed]] = [:]
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["WALKER_UITEST"] = "1"
        app.launchEnvironment["WALKER_SEED_TOKEN"] = user.token
        app.launchEnvironment["WALKER_SEED_USER_ID"] = user.userId
        app.launchEnvironment["WALKER_SEED_USERNAME"] = user.username
        app.launchEnvironment["WALKER_SEED_DEVICE_ID"] = user.deviceId
        app.launchEnvironment["WALKER_SEED_DEVICE_NAME"] = user.deviceName
        app.launchEnvironment["WALKER_SERVER_HOST"] = "127.0.0.1"
        app.launchEnvironment["WALKER_SERVER_PORT"] = String(mockPort)

        if !groupMarkers.isEmpty {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var map: [String: [String: String]] = [:]
            for (gid, seed) in groupMarkers {
                map[gid] = [
                    "messageId": seed.messageId,
                    "createdAt": f.string(from: seed.createdAt),
                ]
            }
            if let data = try? JSONSerialization.data(withJSONObject: map),
               let s = String(data: data, encoding: .utf8) {
                app.launchEnvironment["WALKER_SEED_GROUP_MARKERS"] = s
            }
        }

        if !groupMessageCache.isEmpty {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var map: [String: [[String: Any]]] = [:]
            for (gid, rows) in groupMessageCache {
                map[gid] = rows.map { row in
                    [
                        "authorUserId": row.authorUserId,
                        "authorName": row.authorName as Any,
                        "message": row.message,
                        "createdAt": f.string(from: row.createdAt),
                    ]
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: map),
               let s = String(data: data, encoding: .utf8) {
                app.launchEnvironment["WALKER_SEED_GROUP_MESSAGES"] = s
            }
        }

        app.launch()
        return app
    }
}

/// Persisted per-chat read marker seed. Exercises the "reopen a chat
/// that already has a marker" path that cold-start can't hit.
struct GroupMarkerSeed {
    let messageId: String
    let createdAt: Date
}

/// Pre-populated CoreData message-cache row. Used by tests that need
/// the VM to hydrate a stale snapshot at init (simulates "app was
/// backgrounded / killed, peer sent more messages, user reopens").
struct GroupCachedMessageSeed {
    let authorUserId: String
    let authorName: String?
    let message: String
    let createdAt: Date
}

// MARK: - XCUI sugar

extension XCUIElement {
    /// Like `waitForExistence` but fails the test with a diagnostic
    /// message if the element never shows up. Keeps call sites tidy.
    @discardableResult
    func waitUntilExists(timeout: TimeInterval = 10,
                         message: String? = nil,
                         file: StaticString = #file,
                         line: UInt = #line) -> XCUIElement {
        let exists = waitForExistence(timeout: timeout)
        if !exists {
            XCTFail(message ?? "element \(self) did not appear within \(timeout)s",
                    file: file, line: line)
        }
        return self
    }

    /// True when the element exists AND its centre falls inside the
    /// app frame. `isHittable` is the SDK name for this; renamed
    /// for grep-discoverability in assertions like "newest message
    /// should NOT be on screen at open". No behavioural difference.
    var isOnScreen: Bool { exists && isHittable }
}

// MARK: - Chat accessibility identifiers

/// Single source of truth for a11y ids used by tests. Mirrors the
/// strings hard-coded into the SwiftUI views so a rename at one side
/// requires a compile-time update at the other. Keep flat — no
/// dynamic construction outside these helpers.
enum ChatAID {
    static func message(_ id: String) -> String { "chat.message.\(id)" }
    static let input = "chat.input"
    static let send = "chat.send"
    static let jumpToBottom = "chat.jumpToBottom"
    static let jumpToBottomBadge = "chat.jumpToBottom.badge"
    static func groupRow(_ id: String) -> String { "groupRow.\(id)" }
    enum Tab {
        static let contacts = "tabBar.contacts"
        static let groups = "tabBar.groups"
        static let chats = "tabBar.chats"
        static let settings = "tabBar.settings"
    }
}
