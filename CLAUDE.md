# Walker — Project Knowledge

## Overview
Walker — iOS location-sharing app with group chat, real-time map tracking, and route/history visualization. Positioning: lighter alternative to Life360, filling the Zenly gap (friends/teams/trips, not family surveillance).

- **iOS project:** `/Volumes/dev/projects/walker/ios-walker-v2/`
- **Bundle ID:** `com.tomohavvk.walker`
- **Deployment target:** iOS 18.0
- **Language:** Swift, SwiftUI + UIKit (MKMapView via UIViewRepresentable)

User communicates in Ukrainian. Keep responses terse.

## Architecture

### Core services
- `LocationService` — CLLocationManager wrapper. Requests When-In-Use → then Always (two-step). `allowsBackgroundLocationUpdates = true` set in init. Background mode declared in `walker/Info.plist` (`UIBackgroundModes` array with `location`).
- `LocationRecordingService` — saves filtered locations (10m accuracy threshold) to CoreData + WebSocket.
- `MessageSender` / `MessageHandler` — WebSocket protocol layer.
- `PersistenceController` — CoreData.

### Key files
| File | Purpose |
|---|---|
| `walker/Services/LocationService.swift` | Permission flow, background location |
| `walker/Views/Map/MapView.swift` | MKMapView + annotations + polylines + tracking |
| `walker/Views/Groups/GroupDetailView.swift` | Chat UI (FocusState-based sheet expansion) |
| `walker/Views/Groups/GroupsSheetView.swift` | Groups tab bar + routing |
| `walker/Views/Main/ContentView.swift` | Custom bottom sheet (collapsedHeight=140, expanded toggle) |
| `walker/ViewModels/LocationViewModel.swift` | Selection/tracking/history state |
| `walker/Info.plist` | NSAppTransportSecurity + UIBackgroundModes |

### LocationViewModel state
```
selectedDeviceId       — device whose history polyline is shown
selectedDeviceHistory  — points for the polyline
trackingDeviceId       — map centers on this device until user pans
focusOnDeviceId        — one-shot navigate/zoom (cleared after)
showOwnPolyline        — toggle own polyline (default true)
historyVersion         — bump to force MapView redraw
```

Methods: `selectDevice` (sets selected+tracking), `deselectDevice` (clears all three), `stopTracking` (only tracking), `navigateToDevice`.

### Map behavior contract
- **Tap marker:** toggles select+track+route for that device. Fetches history via `getDeviceLocationHistory`.
- **Tap own blue dot:** if other device selected → deselect + show own polyline; otherwise toggle `showOwnPolyline`.
- **Tap avatar in chat:** `onNavigateToDevice` → `navigateToDevice` (zoom) + `selectDevice` (track+route) + fetch history + collapse sheet.
- **User pans map:** `regionWillChangeAnimated` detects user gesture → `stopTracking()`.
- **Native "follow me" button tapped:** `didChange mode:` → `stopTracking()` (prevents snap-back).
- **Leaving group:** `onDisappear` clears `groupDevicesLocations` + `deselectDevice()` (clears polyline too).
- **Polyline end:** current real-time location appended to history coords so polyline always reaches the marker's dot.
- **Annotation image:** `centerOffset = canvasSize.height/2 - dotCenterY` so coordinate lines up with the DOT center (not the pill label).

### Bottom sheet + chat (GroupDetailView)
- `@Binding var expanded: Bool` passed from ContentView → GroupsSheetView → GroupDetailView.
- `@FocusState inputFocused` on message TextField.
- On focus gained while collapsed: animate expand, set `expandedByFocus = true` flag, scroll-to-bottom after 0.45s.
- On focus gained while already expanded: scroll after 0.05s.
- Keyboard notification scroll is skipped when `expandedByFocus` flag is true (prevents two competing scroll triggers — a recurring issue user flagged).

### Chat scroll layout (flipped-ScrollView trick)
Both `GroupDetailView` and `DirectChatView` use the Telegram/iMessage-style flipped layout. Do NOT revert to `.reversed()` + `defaultScrollAnchor(.bottom)` — that was tried and produced mid-list landings and jumpy load-older.
- `viewModel.messages` stored DESC (idx 0 = newest).
- `ForEach(Array(messages.enumerated()), id: \.element.id)` iterates DESC directly.
- Entire `ScrollView` flipped via `.scaleEffect(x: 1, y: -1)`; each cell un-flipped with the same modifier so text reads upright AND scroll gestures invert (finger drag down reveals older).
- Initial scroll offset 0 == logical top == newest == visual bottom. No manual `scrollTo` hack for first render.
- `loadOlder` appends to DESC tail = logical bottom = visual top, off-screen → no jump while user is reading.
- Prefetch trigger: `onAppear` with `if idx >= viewModel.messages.count - 5 { loadOlder() }`.
- `scrollToBottom(proxy:)` → `proxy.scrollTo(newestId, anchor: .top)` (anchor `.top` in unflipped space = visual bottom after flip).
- No `"bottom"` sentinel needed.

### Offline message queue (iOS)
`walker/Network/OutgoingQueue.swift` — FIFO backed by `UserDefaults` key `outgoingQueue.v1`. Persists pre-encoded JSON frames so user-intent actions survive a disconnect and an app restart.
- `MessageSender` subscribes to `wsClient.$isConnected` and drains on every false→true edge.
- Whitelist in `MessageSender.isQueueable(_:)`: createGroup, joinGroup, createGroupMessage, sendDirectMessage, markDirect/GroupRead, updateDeviceName/Color, openDirectConversation. Everything else (location pings, all `get*`, searchGroups, isPublicIdAvailable) drops when offline — the caller re-queries on screen open.
- Known MVP limitation: no `clientMsgId` round-trip → duplicate-send dedup is heuristic (author + text match).

### WebSocketClient connection truth
`WebSocketClient` adopts `URLSessionWebSocketDelegate`. `isConnected` flips `true` ONLY in `didOpenWithProtocol` and `false` in `didCloseWith` / receive-error. Do NOT flip it synchronously inside `connect()` — the prior implementation did that, lied about connectivity, and both lost offline messages (sends went to `task.send` against a non-yet-open socket) and prevented queue flush on reconnect (no false→true edge).

### Optimistic send (pending placeholders)
Both `DirectMessageDTO` and `GroupMessageDTO` carry a client-only `isPending: Bool = false` flag, excluded from Codable via explicit `CodingKeys`. ViewModels insert a placeholder with `isPending: true` immediately on `sendMessage()`; `onMessageReceived` reconciles by (author == me + exact text match) and replaces in-place. Bubble UI: `.opacity(0.55)` while pending, clock icon instead of checkmark on the receipt row.

### JSONDecoder snake_case pitfall
Do NOT add explicit `CodingKeys` with snake_case raw values to DTOs decoded by `MessageHandler` — the decoder uses `.convertFromSnakeCase`, which converts JSON keys to camelCase BEFORE CodingKeys lookup. A `case isDelta = "is_delta"` mapping will silently fail decode (swallowed by `try?`). Keep CodingKeys-free where possible; when needed (e.g. to exclude `isPending`), list cases without explicit raw values so their stringValue stays camelCase and matches post-conversion.

## Product direction

Competitors: Life360 (family, overloaded, battery drain, weak notifications), Find My (no groups/chat), Zenly (shut down 2023 — left a gap), Glympse (temporary sharing), WhatsApp live location (no ETA/groups).

### 10 killer-feature list (agreed with user)
1. **SOS button** — long-press 3s + 5s countdown; sends GPS to emergency contacts (SMS fallback) and/or groups. Rate limit 3/hr per device.
2. **Ghost Mode / Freeze location** — Zenly-style privacy toggle.
3. **Temporary groups** — auto-expire via `expiresAt`.
4. **Geofences** — draw zones, enter/exit notifications.
5. **Voice Pins** — audio notes anchored to GPS coords.
6. **Real-time ETA** — MKDirections + countdown visible to group.
7. **Offline mesh via MultipeerConnectivity** — P2P over BT when no internet.
8. **Statuses on avatar** (home/moving/DND).
9. **Battery level indicator** on each marker.
10. **Trip recording** — route + geotagged photos + timeline summary.

**MVP priority:** SOS, Ghost Mode, Temporary Groups.

### SOS design (for users not in a group)
- Emergency contacts (phone numbers), SMS fallback via `MFMessageComposeViewController`.
- SOS auto-creates a temporary group; contacts get deeplink.
- One-tap 112/911 fallback.
- Abuse protection: 3s long-press + 5s cancellable countdown, server rate-limit 3/hr, load is trivial (1 JSON + few push).

## Known gotchas / user-validated decisions
- `INFOPLIST_KEY_UIBackgroundModes = location` in pbxproj did NOT produce proper array → caused crash on "Always" grant. Moved to Info.plist as proper `<array>`. Do not re-add to pbxproj.
- `@FocusState` (fires before keyboard) is the correct trigger for expanding the sheet — NOT keyboard notifications (timing fights SwiftUI keyboard avoidance). Confirmed by user.
- Two scroll triggers (keyboard notification + expanded-state change) cause jank. Use a single trigger with proper delay + guard flag.
- Don't use `.ignoresSafeArea(.keyboard)` as the fix for sheet keyboard avoidance — didn't work.

### Chat architecture (Telegram-spec, both group + direct)
Full rewrite to match the reference spec. Applies uniformly to `GroupDetailView`/`GroupDetailViewModel` AND `DirectChatView`/`DirectChatViewModel` — same shape, same reducer, same scroll primitives. No backwards compat — the old timestamp-based `ChatReadState` (`chat.lastRead.group.<id>`) is gone; new keys are `chat.lastRead.v2.{group,direct}.<id>`.

- **Single source of truth: `LastReadMarker`** (`{ messageId: String, createdAt: Date }`), stored JSON-encoded in `ChatReadState`. Carries BOTH the anchor id and its ordering key so we can compare "M newer than marker" without the anchor being loaded in cache — id alone can't be ordered, timestamp alone is clock-skew-ambiguous. Monotonic: writes with `createdAt <= existing.createdAt` are dropped inside `ChatReadState`.
- **Derived unread** — pure function of `(messages, marker)`. `unreadCount = foreignMessages.filter { $0.createdAt > marker.createdAt }.count`; `firstUnreadId` = the oldest such message. Recomputed on every state transition that touches either input. No imperative `+= 1` / `-= 1` counters anywhere.
- **Cold-start floor**: while `marker == nil` AND the server's first page hasn't landed (`!serverPageLanded`), use `max(localCount, serverCount)` so the badge doesn't under-report before the unread tail has been materialised. As soon as either flips, trust the local derivation.
- **Event-driven reducer**: `ChatViewModel.handle(_ event:)`. Events: `initialPageLoaded`, `olderPageLoaded`, `incomingMessage`, `placeholderInserted`, `scrollGeometryChanged(distanceFromBottom:)`, `rowAppearedDuringScroll`, `jumpToBottomTapped` (+ `remoteRead` on direct). MessageHandler's `onMessageReceived`/`applyMessagesPage` are now thin adapters dispatching into the reducer. Keeps side-effect ordering (marker advance → derived recompute → server markRead) in one place.
- **Threshold-based isAtBottom via `.onScrollGeometryChange(for: CGFloat.self)`** (iOS 18+). In the flipped ScrollView, `contentOffset.y` is the distance from the newest message to the viewport's visual bottom — natural mount offset 0 = at bottom. VM compares against `chatAtBottomThreshold = 50pt` which absorbs keyboard inset, scroll-bounce inertia, and ~one row of slack. Replaces the binary `idx == 0 onAppear` detection (which missed edge cases with keyboard / safe-area insets).
- **`markAtBottom()` fires on threshold-crossing** inside the reducer, not via linger timer. Crossing out of threshold just flips `badge.isAtBottom = false`. Drive-by open at bottom with no unread still mark-reads — idempotent on the server.
- **Live badge decrement via `rowAppearedDuringScroll`**: per-row `.onAppear` gated behind a `userScrolled: Bool` (flipped by a simultaneous `DragGesture`) dispatches the event; reducer advances marker if the row is strictly newer and recomputes derived count. Telegram-feel live decrement preserved; gate prevents the initial viewport population from silently zeroing unread.
- **`.scrollPosition(id:)` routed through non-observed `ScrollAnchor` class** + manual `Binding(get/set)`. SwiftUI's per-frame binding writeback during scroll must NOT invalidate this view's body (would rebuild the 500+ row LazyVStack at 60fps). Required (not optional) to keep a reader's current row stable when an incoming message prepends at DESC idx 0.
- **`ChatUnreadBadge` stays an isolated `ObservableObject`** (plain `let badge` on the VM). The tiny `JumpToBottomOverlay` subview `@ObservedObject`s it; parent chat body does not subscribe. Per-scroll-tick badge mutations invalidate only the 40×40 overlay, never the row ForEach.
- **Cache-first open with staleness gate**. `VM.init` synchronously hydrates from CoreData and sets `didLoadInitialPage = !messages.isEmpty`. View's `onAppear` fires `loadMessages()` when `messages.isEmpty || viewModel.cacheAppearsStale`. `cacheAppearsStale := (group.unreadCount ?? 0) > badge.unreadCount` — server knows more unread than we've derived locally, so the cache is stale and we MUST refetch. Without this gate, warm-cache + offline-peer-sent-messages reopens lands at newest-cached (not first unread on server) — the "завжди відкривається на останньому" bug. Only redundant same-state fetches cause the scroll-diff freeze; a staleness-gated fetch is safe. Reconnect flush still fires an unconditional fetch to reconcile pending placeholders.
- **Debounced list-mirror** (200ms `Task.sleep` inside the overlay's `onChange(of: badge.unreadCount)`). Group → `GroupsViewModel.myGroups[i].unreadCount`. Direct → `DirectChatsViewModel.conversations[i].unreadCount`. Collapses a 50-unread smooth scroll to one UserDefaults write via the list VM's `didSet { persistCache() }`. Overlay owns the mirror so the parent isn't subscribed. `.onDisappear` flushes the final value immediately to cover fast-exit races.
- **Initial landing via composite `LandingKey(didLoadInitialPage, landingTargetVersion)`**: `.task(id: LandingKey(...))` → `proxy.scrollTo(firstUnreadId, anchor: .bottom)` in the flipped LazyVStack. `.bottom` pre-flip = visual top post-flip. Opacity gate (`scrollReady`) hides the "newest at bottom" flash before the scroll commits. `landingTargetVersion` (@Published on VM) bumps on `firstUnreadId` nil → non-nil transitions inside `recomputeDerivedState`; view task re-fires so a server page that lands AFTER the warm-cache mount (when firstUnreadId was nil) still re-anchors to the true first unread. Guarded by `!userScrolled` so a reader who's already scrolled isn't yanked. Do NOT bump on non-nil → nil (jumpToBottom clearing the target) — only nil-to-set triggers a landing.
- **Initial-fetch sizing on stale/cold opens**: `loadMessages()` asks for `min(groupChatMaxInitialFetch=500, max(defaultPageSize=20, (group.unreadCount ?? 0) + 5))`. When server says 95 unread, the first page must include all 95 or `firstUnreadId` resolves to "oldest of the newest 20" (msg 81 of 100) — visually "opens at newest, not last-read". Ceiling prevents pathological multi-thousand-row fetches. `lastRequestedLimit` picks up this larger ask so the short-page guard doesn't mis-trip.
- **Mid-scroll horizontal shift fix** — `.padding(.horizontal, 8)` applied per-row, NOT on the enclosing `LazyVStack`. When inserting at DESC idx 0 during a LazyVStack re-diff, a stack-level horizontal pad leaves a one-frame window where the newly materialised row is measured before the padding is applied → contentW transiently > containerW → ScrollView exposes horizontal scrollability → `offsetX` jumps 0→8 for one frame → visible "avatar slams to screen edge, then snaps back". Per-row padding keeps each row pre-constrained to `containerW − 16` so no transient overflow. Also `.scrollPosition(id:, anchor: .bottomLeading)` (not `.bottom`) — `.bottom` has UnitPoint x=0.5 which interacts badly with the Y-flip during anchor re-computation on insert.
- **Buffer foreign messages during active scroll** — `.onScrollPhaseChange` → `GroupChatEvent.scrollPhaseChanged(isActive: Bool)` event. While scroll is tracking/interacting/decelerating, incoming foreign messages are stashed in `pendingForeignIncoming` + written to CoreData cache inline (so they survive an app kill) but NOT inserted into the `@Published messages` array — a mid-scroll LazyVStack re-diff fighting the physics pipeline produces a visible freeze. On phase → idle the buffer is drained in a single `messages = newArray` assignment wrapped in `withTransaction(disablesAnimations: true)`. Badge count stays stale for the scroll duration; user sees it catch up on release (sub-second for typical flings).
- **Pill bounce-back fix** — `scrollToBottom(proxy:)` must write `scrollAnchor.id = newestId` manually BEFORE `proxy.scrollTo(newestId, anchor: .top)`. `proxy.scrollTo` is imperative and does NOT propagate through the `.scrollPosition(id:)` binding; without the manual write, the binding keeps its old id (e.g. firstUnreadId) and any subsequent body re-render re-applies `.scrollPosition(id: oldId, anchor: .bottom)`, snapping scroll back to the start. Pill tap also sets `userScrolled = true` so any later initial-landing re-anchor stays its hand.
- **What's no longer in the code**: `watermark: Date?`, `initialWatermark`, `hasProgressed`, `max(local, server)` forever-gate, `markRowVisibleDuringScroll` on the hot path (replaced by reducer event), `markReadTask` 1.5s linger timer, `scrollPhaseChange`, per-row idx-0 `onAppear` at-bottom detection. The reducer's `scrollGeometryChanged` subsumes all of that.
- **`lastRequestedLimit` asymmetric page-size guard** — retained. If the initial request ever asks for >defaultPageSize rows (e.g. to cover a big unread tail), the caller-supplied `pageSize: 20` argument to `applyMessagesPage` would mis-trip `hasMoreHistory=false` on a legit 20-row reply. Merge uses `max(pageSize, lastRequestedLimit)` for the short-page check.

## Pending (from earlier sessions, not yet done)
- ATS hardening (currently `NSAllowsArbitraryLoads = true`)
- Unit/integration tests
- Rate limiter overhaul: per-type quotas, token bucket, TTL eviction, IP-limit on `/register` and `/ws` upgrade (see chat — plan drafted)
- `clientMsgId` round-trip for exactly-once send dedup
- Group read receipts (requires server broadcast + per-member lastReadAt list)
- Ghost Mode, Temporary Groups, SOS (MVP killer features)
- **Port the three group-chat landing fixes to `DirectChatView` / `DirectChatViewModel`**: initial-fetch sizing (`unreadCount + 5` capped at 500), `cacheAppearsStale` refetch gate, `landingTargetVersion` nil→non-nil bump + composite `LandingKey` for `.task(id:)`, and the pill-tap `scrollAnchor.id` manual write + `userScrolled=true`. Direct chat currently has none of these — it still has the original warm-cache bug and (likely) the pill bounce-back. User explicitly paused this pending verification that group-chat works in production.

## Done in recent sessions
- Delta sync + cursor pagination for groups, direct conversations, messages (both directions).
- pgx direct Query/Scan on hot reads; raw multi-VALUES INSERT for batch location writes.
- goccy/go-json drop-in on hot marshal paths.
- Pre-marshaled broadcast frames (1 marshal per broadcast regardless of recipients).
- `Bus`/`Deliverer` abstraction prepared for Redis swap (still single-instance).
- Hub `groupMembers` online cache with Track/Untrack on join/leave/disconnect.
- Offline message queue (iOS) + WebSocketClient delegate-based connection truth.
- Optimistic send placeholders with `isPending` flag.
- Flipped-scrollview chat layout (Telegram-style).
- Read receipt shown only on last outgoing message (direct chat).
- Group chat unread/read-state: land on first-unread on open (`ChatReadState` watermark in UserDefaults), live-decrementing jump-to-bottom badge via isolated `ChatUnreadBadge` sub-ObservableObject, `.scrollPosition(id:)` with non-observed-class binding for stable reader position on inbound prepend, cache-first open (no fetch unless cold), immediate `markAtBottom` on user-driven scroll to newest (no linger).
- **Full chat rewrite to match Telegram spec** (both group + direct): `LastReadMarker` (id+createdAt) as single source of truth, derived unread from `(messages, marker)`, event-driven reducer `ChatViewModel.handle(_:)`, threshold-based isAtBottom via `.onScrollGeometryChange` (50pt absorbs keyboard/safe-area/inertia), no imperative counter mutations, DirectChat fully ported to the unified architecture.
- **XCUITest infrastructure for group chat landing** (`walkerUITests/`): in-process `MockWSServer` (NWListener + NWProtocolWebSocket, paginates `get_group_messages` like the live server — honors `limit`/`before`/`offset`); `AppLauncher` injects `WALKER_UITEST=1` + seeded credentials + `WALKER_SEED_GROUP_MARKERS` (marker) + `WALKER_SEED_GROUP_MESSAGES` (CoreData cache pre-seed); `WalkerApp.testSeedBootstrap()` wipes per-user state and hydrates those. Hidden accessibility debug panel in `GroupDetailView` (gated on `#if DEBUG && WALKER_UITEST`) exposes `marker.messageId / firstUnreadId / messages.count / badge.unreadCount / badge.isAtBottom` so XCTest failures can distinguish "VM wrong" from "VM correct, scroll raced". 8 landing tests cover: cold-start, reopen-with-marker, huge-unread-tail (100/5), even-split (100/50), warm-cache reopen (stale CoreData + fresh server page), all-read, small-tail, jumpToBottom tap. See `GroupChatLandingTests.swift`.
- **Three group-chat landing bugs fixed (this session):** (1) initial page too small when `unreadCount > defaultPageSize` — fetch `max(pageSize, unreadCount+5)` capped at `groupChatMaxInitialFetch=500`. (2) warm-cache stale-server race — `cacheAppearsStale` gate on view `onAppear` refetches; `landingTargetVersion` bump on nil→non-nil firstUnreadId re-anchors `.task(id:)` when the server page lands AFTER the sync cache hydrate already parked the view at newest cached. (3) jump-to-bottom pill bounce-back — `proxy.scrollTo` doesn't write through `.scrollPosition(id:)` binding; `scrollToBottom(proxy:)` now manually sets `scrollAnchor.id = newestId` and pill tap flips `userScrolled = true` to disarm future re-anchor. All three have dedicated XCUITest coverage.
