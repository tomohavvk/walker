import Foundation
import Network

/// In-process WebSocket server used by UI tests to exercise the app's
/// real WS path (``WebSocketClient`` + ``MessageSender`` +
/// ``MessageHandler``) against deterministic, test-controlled
/// responses. The live dev server's message delivery is too flaky for
/// assertion-level tests, so we substitute a scripted peer.
///
/// Single-client model: the server assumes ONE connected client per
/// test (the app). Auth is not validated — the WS handshake is
/// accepted as soon as it arrives. Binding user identity is the
/// test's job (it writes a `StoredCredentials` into the launched
/// app via `WALKER_SEED_USER_ID`), so the server doesn't need to
/// validate or care about Bearer tokens.
///
/// Lifecycle:
///   1. `let server = MockWSServer()`
///   2. `let port = try await server.start()`
///   3. `server.scenario = Scenario(...)` (may also be set before start)
///   4. Pass `port` into the app via `WALKER_SERVER_PORT` env var
///   5. `server.stop()` in tearDown.
final class MockWSServer {
    // MARK: - Scenario

    /// Dictates the server's replies. All payload dictionaries use
    /// snake_case keys so the app's `.convertFromSnakeCase` decoder
    /// round-trips cleanly. Helper constructors below keep call sites
    /// terse.
    struct Scenario {
        /// Returned verbatim as `get_groups.groups`.
        var groups: [[String: Any]] = []
        /// Keyed by group_id. Returned for `get_group_messages` on
        /// that group — ordered as given (app expects DESC).
        var groupMessages: [String: [[String: Any]]] = [:]
        /// Returned for `get_direct_conversations`.
        var directConversations: [[String: Any]] = []
        /// Returned for `get_contacts`.
        var contacts: [[String: Any]] = []
    }

    // MARK: - Public API

    /// Thread-safe set of what the server should reply with. The
    /// background connection queue reads this on every inbound frame
    /// so tests can mutate scenario *after* the app is already
    /// connected (e.g. to prepare the reply for a second fetch).
    var scenario: Scenario {
        get { lock.withLock { _scenario } }
        set { lock.withLock { _scenario = newValue } }
    }

    /// Every frame the server has observed from the client, in order.
    /// Useful for asserting the client called `mark_group_read` after
    /// landing at bottom, etc.
    var observed: [[String: Any]] {
        lock.withLock { _observed }
    }

    private var _scenario = Scenario()
    private var _observed: [[String: Any]] = []
    private let lock = NSLock()

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private let queue = DispatchQueue(label: "walker.mockws")

    // MARK: - Lifecycle

    /// Start listening on an ephemeral port and return it. Resolves
    /// when the listener reaches `.ready`; rejects on a failed bind
    /// (e.g. if something else already owns the chosen port).
    func start() async throws -> UInt16 {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false
        params.defaultProtocolStack.applicationProtocols.insert(options, at: 0)

        let listener = try NWListener(using: params, on: .any)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard !resumed else { return }
                    resumed = true
                    if let p = listener.port?.rawValue { cont.resume(returning: p) }
                    else { cont.resume(throwing: MockError.noPort) }
                case .failed(let err):
                    guard !resumed else { return }
                    resumed = true
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            listener.start(queue: self.queue)
        }
        return port
    }

    func stop() {
        queue.sync {
            for c in connections { c.cancel() }
            connections.removeAll()
        }
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receiveNext(on: connection)
            case .failed, .cancelled:
                self?.queue.async {
                    self?.connections.removeAll { $0 === connection }
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// One-shot receive → dispatch → schedule next. URLSessionWebSocket
    /// on the client side chunks each frame into one `receiveMessage`
    /// callback, so this is safe to loop without framing concerns.
    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let error = error {
                NSLog("[MockWS] receive error: \(error)")
                connection.cancel()
                return
            }
            if let context, let meta = context.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata, meta.opcode == .close {
                connection.cancel()
                return
            }
            if let data, !data.isEmpty {
                self.handle(data: data, on: connection)
            }
            self.receiveNext(on: connection)
        }
    }

    private func handle(data: Data, on connection: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        let payload = json["data"] as? [String: Any] ?? [:]

        lock.withLock { _observed.append(json) }

        switch type {
        case "get_groups":
            // `is_delta` is REQUIRED by the app's Response decoder; with
            // `.convertFromSnakeCase` it arrives as `isDelta`. Always
            // respond as a non-delta (full replacement) since a cold
            // test run has no cache — the `since` filter never applies.
            reply(type: "get_groups",
                  data: ["groups": _scenarioSnapshot().groups, "is_delta": false],
                  on: connection)
        case "get_group_messages":
            // Mirrors the live server's cursor pagination so tests can
            // reproduce "marker is outside the first loaded page" bugs.
            // Scenario stores msgs DESC (newest first). `before` is an
            // ISO8601 cursor — return messages strictly older than it.
            // `limit` defaults to 20 (matches `AppConfig.defaultPageSize`)
            // when absent so callers that don't pass one still get paged.
            let gid = (payload["group_id"] as? String) ?? ""
            let all = _scenarioSnapshot().groupMessages[gid] ?? []
            let limit = (payload["limit"] as? Int) ?? 20
            let offset = (payload["offset"] as? Int) ?? 0
            var slice = all
            if let beforeStr = payload["before"] as? String,
               let beforeDate = Self.iso8601.date(from: beforeStr)
                    ?? ISO8601DateFormatter().date(from: beforeStr) {
                slice = slice.filter { m in
                    guard let s = m["created_at"] as? String,
                          let d = Self.iso8601.date(from: s)
                                ?? ISO8601DateFormatter().date(from: s) else { return false }
                    return d < beforeDate
                }
            }
            if offset > 0 { slice = Array(slice.dropFirst(offset)) }
            if slice.count > limit { slice = Array(slice.prefix(limit)) }
            reply(type: "get_group_messages", data: ["messages": slice], on: connection)
        case "mark_group_read":
            let gid = (payload["group_id"] as? String) ?? ""
            reply(type: "mark_group_read", data: [
                "group_id": gid,
                "read_at": Self.iso8601.string(from: Date()),
            ], on: connection)
        case "get_direct_conversations":
            reply(type: "get_direct_conversations",
                  data: ["conversations": _scenarioSnapshot().directConversations, "is_delta": false],
                  on: connection)
        case "get_contacts":
            reply(type: "get_contacts",
                  data: ["contacts": _scenarioSnapshot().contacts, "is_delta": false],
                  on: connection)
        case "create_group_message":
            // Echo the send back as a persisted message so optimistic-
            // send tests can reconcile.
            let gid = (payload["group_id"] as? String) ?? ""
            let text = (payload["message"] as? String) ?? ""
            let echo: [String: Any] = [
                "id": UUID().uuidString,
                "group_id": gid,
                "author_user_id": "app-user",
                "author_name": "Me",
                "author_color": "#4B7BEC",
                "message": text,
                "created_at": Self.iso8601.string(from: Date()),
            ]
            reply(type: "create_group_message", data: echo, on: connection)
        default:
            // Silently ignore get_device_location_history, persist_location,
            // group_devices_locations, searchGroups etc. The app's flow
            // tolerates these being silent — they're background queries
            // whose absence doesn't block the chat UI under test.
            break
        }
    }

    private func reply(type: String, data: [String: Any], on connection: NWConnection) {
        let envelope: [String: Any] = ["type": type, "data": data]
        guard let bytes = try? JSONSerialization.data(withJSONObject: envelope) else {
            NSLog("[MockWS] failed to encode reply type=\(type)")
            return
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ws-text", metadata: [meta])
        connection.send(content: bytes, contentContext: context, isComplete: true,
                        completion: .contentProcessed { err in
            if let err { NSLog("[MockWS] send error: \(err)") }
        })
    }

    private func _scenarioSnapshot() -> Scenario {
        lock.withLock { _scenario }
    }

    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    enum MockError: Error {
        case noPort
    }
}

// MARK: - Helpers

extension MockWSServer.Scenario {
    /// Build the `groups[*]` dict the app decodes into `GroupDTO`.
    /// Keys here are what the live backend would emit on the wire.
    static func makeGroup(id: String,
                          name: String,
                          ownerUserId: String = "owner-user",
                          unreadCount: Int = 0,
                          isJoined: Bool = true,
                          memberCount: Int = 2) -> [String: Any] {
        let now = ISO8601DateFormatter().string(from: Date())
        return [
            "id": id,
            "name": name,
            "owner_user_id": ownerUserId,
            "is_public": false,
            "public_id": NSNull(),
            "description": NSNull(),
            "member_count": memberCount,
            "created_at": now,
            // Required by GroupDTO decoder. Keep at same instant as
            // created_at — tests don't care about update ordering.
            "updated_at": now,
            "unread_count": unreadCount,
            "is_joined": isJoined,
        ]
    }

    /// Build a single `GroupMessageDTO` payload. `createdAt` is an
    /// ISO8601 string so tests can be explicit about ordering.
    static func makeMessage(id: String,
                            groupId: String,
                            authorUserId: String,
                            authorName: String,
                            text: String,
                            createdAt: Date) -> [String: Any] {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "id": id,
            "group_id": groupId,
            "author_user_id": authorUserId,
            "author_name": authorName,
            "author_color": "#4B7BEC",
            "message": text,
            "created_at": f.string(from: createdAt),
        ]
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
