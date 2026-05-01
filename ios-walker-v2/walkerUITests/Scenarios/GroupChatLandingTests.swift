import XCTest

/// Landing tests for the group-chat screen, run against an in-process
/// ``MockWSServer`` instead of the live backend. The mock replies with
/// a deterministic scenario so each test pins exactly what the app
/// sees at open — which is the input this suite cares about.
///
/// Why through-the-UI instead of directly inspecting VM state: the
/// bug this suite was born to catch was a SwiftUI scroll-position
/// race — VM state said "firstUnread set, isAtBottom false" but the
/// actual rendered viewport showed the newest message. Only a test
/// that reads hit-testability from the real render tree could
/// distinguish the two.
final class GroupChatLandingTests: XCTestCase {

    var server: MockWSServer!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockWSServer()
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
    }

    // MARK: - 1. Cold start — marker=nil, many unread

    /// Canonical bug reproduction #1: first-ever open of a group with
    /// K unread messages. Marker does not exist in UserDefaults — the
    /// cold-start path. Must land on the OLDEST unread, not newest.
    @MainActor
    func test_coldStart_landsOnFirstUnread() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 25,
            readThrough: nil          // marker=nil — first-ever visit
        )

        try await assertLanded(
            on: fixture.texts[0],                       // oldest foreign = peer-msg-1
            newestHiddenBehindViewport: fixture.texts.last!,
            expectedBadge: 25,
            app: fixture.app
        )
    }

    // MARK: - 2. Reopen with existing marker + new messages

    /// Canonical bug reproduction #2 — the case the user actually sees
    /// in production: they've read up through message N, closed the
    /// chat, peer sent M new messages, they reopen. Must land on N+1,
    /// not on newest.
    ///
    /// Seeds a `ChatReadState` marker pointing at message 20 of 25
    /// before launch. The 5 remaining messages (21..25) are the
    /// unread tail. Expected landing: peer-msg-21.
    @MainActor
    func test_reopenWithMarker_landsOnFirstMessageAfterMarker() async throws {
        // 50 total, marker on msg-25 → 25-message unread tail. Sized
        // so the tail overflows viewport several times — matches the
        // overflow budget of `test_coldStart_landsOnFirstUnread` so
        // both tests assert the same "newest pushed off-screen" shape.
        let fixture = try await launchGroupChat(
            messageCount: 50,
            readThrough: 24           // index into 0-based `texts`; marker on msg-25
        )

        try await assertLanded(
            on: fixture.texts[25],                      // peer-msg-26 — first after marker
            newestHiddenBehindViewport: fixture.texts.last!,
            expectedBadge: 25,
            app: fixture.app
        )
    }

    // MARK: - 2b. Reopen with HUGE unread tail — marker early in history

    /// Canonical production bug: user had read only the first few
    /// messages of a long-running group, closed the app, 90+ new
    /// messages arrived, they reopen. The live server paginates at
    /// `AppConfig.defaultPageSize=20` per `get_group_messages` reply;
    /// if the VM lands using just the newest 20 rows, `firstUnreadId`
    /// resolves to the oldest-of-the-newest-20 (msg 81 of 100) — NOT
    /// the actual first unread (msg 6). Visually indistinguishable
    /// from "opens at newest" unless the user scrolls up.
    ///
    /// This test pins the correct behavior by asking the mock to
    /// paginate exactly like the live server, then asserting we land
    /// on msg 6 — forcing the VM to fetch a bigger initial page when
    /// it knows the unread tail overflows pageSize.
    @MainActor
    func test_reopenWithHugeUnreadTail_landsOnFirstUnreadNotMidTail() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 100,
            readThrough: 4            // marker on msg-5 → 95 unread (msgs 6..100)
        )

        try await assertLanded(
            on: fixture.texts[5],                       // peer-msg-6 — the real first unread
            newestHiddenBehindViewport: fixture.texts.last!,
            expectedBadge: 95,
            app: fixture.app
        )
    }

    // MARK: - 2c. 50 read + 50 unread — the user-reported shape

    /// User-reported bug shape: 100 total, first half read, second half
    /// unread. Marker sits exactly on msg-50. Must land on msg-51, not
    /// on msg-100 / mid-tail.
    @MainActor
    func test_reopenWithEvenSplit_landsOnFirstUnread() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 100,
            readThrough: 49           // marker on msg-50 → msgs 51..100 unread
        )

        try await assertLanded(
            on: fixture.texts[50],                      // peer-msg-51
            newestHiddenBehindViewport: fixture.texts.last!,
            expectedBadge: 50,
            app: fixture.app
        )
    }

    // MARK: - 2d. Warm-cache reopen — cache has stale read msgs, server has unread tail

    /// The *actual* production bug the user keeps seeing: app was
    /// backgrounded/killed while the chat was in the "all caught up"
    /// state (cache has msgs 1..50, marker on msg-50). Peer sends 50
    /// more messages while the app is offline. Server now has 100
    /// total; its `get_groups.unreadCount` reflects 50. App relaunches,
    /// user taps the chat.
    ///
    /// Expected: land on msg-51.
    /// Bug shape: VM hydrates cache synchronously at init →
    /// `didLoadInitialPage=true`, `firstUnreadId=nil` (cache has
    /// nothing newer than marker). View's `.task(id: didLoadInitialPage)`
    /// fires ONCE with firstUnreadId==nil → no scroll → visual bottom
    /// anchor == newest *cached* row == msg-50. Server page lands
    /// later via `reconnectFlushed`, firstUnreadId becomes msg-51, but
    /// `didLoadInitialPage` was already true so `.task(id:)` does NOT
    /// re-fire. User sees msg-50 at the bottom and thinks "chat opened
    /// at the newest message".
    @MainActor
    func test_warmCacheReopen_landsOnFirstUnreadAfterServerPage() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 100,
            readThrough: 49,          // marker on msg-50
            cacheReadThrough: 49      // cache has only msgs 1..50 — stale
        )

        try await assertLanded(
            on: fixture.texts[50],                      // peer-msg-51
            newestHiddenBehindViewport: fixture.texts.last!,
            expectedBadge: 50,
            app: fixture.app
        )
    }

    // MARK: - 3. Fully-read chat — marker on newest

    /// Opening a chat where the user has already read everything must
    /// land at the bottom (newest visible), with the jump-to-bottom
    /// pill hidden. No unread → no badge, no "scroll up" affordance.
    @MainActor
    func test_allRead_landsOnNewestPillHidden() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 10,
            readThrough: 9            // marker on newest — nothing unread
        )

        // Newest must be hit-testable; no pill.
        let newest = fixture.app.staticTexts[fixture.texts.last!]
        newest.waitUntilExists(timeout: 10, message: "Newest bubble never appeared")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(newest.isHittable, "Newest bubble should be on screen when chat is fully read")

        let pill = fixture.app.buttons[ChatAID.jumpToBottom]
        XCTAssertFalse(
            pill.exists,
            "Jump-to-bottom pill must be hidden when isAtBottom && unreadCount==0"
        )
    }

    // MARK: - 4. Unread tail fits in viewport

    /// With only a handful of unread messages (small enough to fit on
    /// screen alongside the newest), the landing should still be on
    /// firstUnread. Both firstUnread AND newest should be on screen;
    /// the pill may or may not show depending on whether the full
    /// unread tail is above the at-bottom threshold. We only assert
    /// the landing + badge count.
    @MainActor
    func test_smallUnreadTail_landsOnFirstUnread() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 3,
            readThrough: nil
        )

        let firstUnread = fixture.app.staticTexts[fixture.texts[0]]
        firstUnread.waitUntilExists(timeout: 10, message: "First unread bubble never appeared")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(
            firstUnread.isHittable,
            "First unread bubble should be on screen when the whole unread tail fits"
        )
    }

    // MARK: - 5. Jump-to-bottom tap advances marker + hides pill

    /// Tapping the jump-to-bottom pill must: (a) scroll to newest,
    /// (b) hide itself because isAtBottom flipped true AND marker
    /// advanced to newest so derived unreadCount is 0, (c) fire
    /// `mark_group_read` to the server.
    @MainActor
    func test_jumpToBottomTap_clearsBadgeAndMarksRead() async throws {
        let fixture = try await launchGroupChat(
            messageCount: 25,
            readThrough: nil
        )

        let pill = fixture.app.buttons[ChatAID.jumpToBottom]
        pill.waitUntilExists(timeout: 10, message: "Pill should be visible after landing on firstUnread")
        pill.tap()

        // Wait for the scroll animation + state flip.
        try await Task.sleep(nanoseconds: 800_000_000)

        let newest = fixture.app.staticTexts[fixture.texts.last!]
        XCTAssertTrue(newest.isHittable, "After pill tap, newest bubble must be on screen")

        XCTAssertFalse(
            pill.exists,
            "Pill must disappear once caught up (isAtBottom=true, unread=0)"
        )

        // Confirm the server saw mark_group_read for this group. The
        // mock records every inbound frame — an assertion against it
        // keeps "user caught up → server notified" honest.
        let saw = server.observed.contains { frame in
            guard (frame["type"] as? String) == "mark_group_read",
                  let data = frame["data"] as? [String: Any],
                  (data["group_id"] as? String) == fixture.groupId else { return false }
            return true
        }
        XCTAssertTrue(saw, "Server should have received mark_group_read after reaching bottom")
    }

    // MARK: - Helpers

    /// Common boilerplate: seed N peer messages, optionally persist a
    /// marker pointing at `readThrough` (0-based index into the sent
    /// texts), start the mock, launch the app, tap the groups tab,
    /// open the group. Returns the handles callers need for assertions.
    @MainActor
    private func launchGroupChat(
        messageCount: Int,
        readThrough: Int?,
        cacheReadThrough: Int? = nil,
        file: StaticString = #file,
        line: UInt = #line
    ) async throws -> ChatFixture {
        let appUser = TestUser.make(label: "a")

        let groupId = "g-\(UUID().uuidString.prefix(8))"
        let now = Date()

        // Build messages spaced 1s apart so createdAt ordering is
        // unambiguous. ASC build, DESC for the wire.
        var orderedAsc: [[String: Any]] = []
        var texts: [String] = []
        var dtos: [(id: String, createdAt: Date, text: String)] = []
        for i in 0..<messageCount {
            let text = "peer-msg-\(i + 1)"
            texts.append(text)
            let createdAt = now.addingTimeInterval(TimeInterval(i))
            let id = "m-\(i)"
            dtos.append((id: id, createdAt: createdAt, text: text))
            orderedAsc.append(
                MockWSServer.Scenario.makeMessage(
                    id: id, groupId: groupId,
                    authorUserId: "peer-user",
                    authorName: "Peer",
                    text: text,
                    createdAt: createdAt
                )
            )
        }

        // Server unread count = strictly-newer-than-marker count, to
        // mirror what the live server would emit.
        let serverUnread: Int = {
            guard let idx = readThrough else { return messageCount }
            return messageCount - 1 - idx
        }()

        var scenario = MockWSServer.Scenario()
        scenario.groups = [
            MockWSServer.Scenario.makeGroup(
                id: groupId,
                name: "UITest Landing",
                unreadCount: serverUnread
            )
        ]
        scenario.groupMessages[groupId] = Array(orderedAsc.reversed())   // DESC
        server.scenario = scenario

        let port = try await server.start()

        // Convert readThrough index → seed marker for this group.
        var markers: [String: GroupMarkerSeed] = [:]
        if let idx = readThrough {
            let anchor = dtos[idx]
            markers[groupId] = GroupMarkerSeed(messageId: anchor.id, createdAt: anchor.createdAt)
        }

        // Optional warm-cache seed: the first (cacheReadThrough+1)
        // messages get written to CoreData BEFORE the app opens the
        // chat, reproducing "app had the chat, was killed, peer sent
        // more" state.
        var cacheSeed: [String: [GroupCachedMessageSeed]] = [:]
        if let idx = cacheReadThrough {
            cacheSeed[groupId] = dtos.prefix(idx + 1).map { d in
                GroupCachedMessageSeed(
                    authorUserId: "peer-user",
                    authorName: "Peer",
                    message: d.text,
                    createdAt: d.createdAt
                )
            }
        }

        let app = AppLauncher.launch(
            as: appUser, mockPort: port,
            groupMarkers: markers,
            groupMessageCache: cacheSeed
        )

        let groupsTab = app.buttons[ChatAID.Tab.groups]
        groupsTab.waitUntilExists(timeout: 10, message: "Groups tab button never appeared",
                                  file: file, line: line)
        groupsTab.tap()

        let row = app.descendants(matching: .any)
            .matching(identifier: ChatAID.groupRow(groupId)).firstMatch
        row.waitUntilExists(timeout: 15, message: "Group row never showed up — get_groups reply not rendered",
                            file: file, line: line)
        row.tap()

        // Wait for at least one bubble so the detail view has settled.
        let someBubble = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "peer-msg-")
        ).firstMatch
        someBubble.waitUntilExists(timeout: 10, message: "No message bubble rendered after opening group",
                                   file: file, line: line)

        return ChatFixture(app: app, groupId: groupId, texts: texts)
    }

    /// Standard landing assertion: the expected first bubble is
    /// visible, the newest bubble is off-screen (too many rows to fit),
    /// and the pill shows the expected unread count.
    @MainActor
    private func assertLanded(
        on expectedFirstText: String,
        newestHiddenBehindViewport newestText: String,
        expectedBadge: Int,
        app: XCUIApplication,
        file: StaticString = #file,
        line: UInt = #line
    ) async throws {
        // SwiftUI takes one render pass to settle the initial scroll.
        // Without this sleep the sampled hit-testability races mid-scroll.
        try await Task.sleep(nanoseconds: 500_000_000)

        let firstUnread = app.staticTexts[expectedFirstText]
        let newest = app.staticTexts[newestText]

        // Pull VM state from the hidden debug panel so a failure
        // message can distinguish "VM picked wrong firstUnread" from
        // "VM correct, scroll didn't honour it".
        let dbg = "marker=\(app.staticTexts["debug.marker.messageId"].label) "
            + "firstUnread=\(app.staticTexts["debug.firstUnreadId"].label) "
            + "count=\(app.staticTexts["debug.messages.count"].label) "
            + "unread=\(app.staticTexts["debug.badge.unreadCount"].label) "
            + "atBottom=\(app.staticTexts["debug.badge.isAtBottom"].label)"

        XCTAssertTrue(
            firstUnread.isOnScreen,
            "First unread bubble ('\(expectedFirstText)') should be on screen at open. "
            + "Present: \(firstUnread.exists). Hit-testable: \(firstUnread.isHittable). [\(dbg)]",
            file: file, line: line
        )
        XCTAssertFalse(
            newest.isHittable,
            "Newest bubble ('\(newestText)') should be off-screen at open. [\(dbg)]",
            file: file, line: line
        )

        let pill = app.buttons[ChatAID.jumpToBottom]
        XCTAssertTrue(
            pill.exists,
            "Jump-to-bottom pill should be visible when opened above the bottom",
            file: file, line: line
        )

        let badge = app.staticTexts[ChatAID.jumpToBottomBadge]
        if badge.exists {
            XCTAssertEqual(
                badge.label, "\(expectedBadge)",
                "Badge should show the expected unread count at open",
                file: file, line: line
            )
        }
    }
}

/// Bundle of handles every landing test reaches into — the launched
/// app, the synthetic group's id, and the message texts in send order
/// (idx 0 = oldest). Ordering matters for landing assertions so we
/// expose the array rather than just first/last.
private struct ChatFixture {
    let app: XCUIApplication
    let groupId: String
    let texts: [String]
}
