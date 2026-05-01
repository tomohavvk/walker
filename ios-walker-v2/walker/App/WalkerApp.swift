import SwiftUI
import Combine
import os

private enum AuthPhase: Equatable {
    case checking
    case needsAuth
    case authenticated(StoredCredentials)
}

@main
struct WalkerApp: App {
    @State private var phase: AuthPhase = .checking

    @State private var wsClient: WebSocketClient?
    @State private var messageSender: MessageSender?
    @State private var messageHandler: MessageHandler?
    @State private var locationService: LocationService?
    @State private var locationRecordingService: LocationRecordingService?

    @StateObject private var locationViewModel = LocationViewModel()
    private let persistenceController = PersistenceController()
    private let credentialStore = CredentialStore()
    @State private var authExpiredCancellable: AnyCancellable?
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "App")

    var body: some Scene {
        WindowGroup {
            switch phase {
            case .checking:
                ProgressView("Loading…")
                    .task { bootstrap() }

            case .needsAuth:
                AuthView(viewModel: AuthViewModel(
                    credentialStore: credentialStore,
                    prefillUsername: credentialStore.readUsername(),
                    prefillDeviceName: credentialStore.readDeviceName(),
                    onAuthenticated: { creds in
                        connect(with: creds)
                    }
                ))

            case .authenticated(let creds):
                if let wsClient, let messageSender, let messageHandler,
                   let locationService, let locationRecordingService {
                    ContentView(
                        wsClient: wsClient,
                        messageSender: messageSender,
                        messageHandler: messageHandler,
                        locationService: locationService,
                        locationRecordingService: locationRecordingService,
                        persistenceController: persistenceController,
                        userId: creds.userId,
                        deviceId: creds.deviceId,
                        locationViewModel: locationViewModel
                    )
                } else {
                    ProgressView("Connecting…")
                        .onAppear { connect(with: creds) }
                }
            }
        }
    }

    /// Initial launch path: try to resume a stored session, otherwise show auth.
    private func bootstrap() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["WALKER_UITEST"] == "1" {
            testSeedBootstrap()
            return
        }
        #endif

        // Generate & persist a device id right away so AuthView → signup/login
        // can send it up with the credentials.
        _ = credentialStore.getOrCreateDeviceId()

        if let creds = credentialStore.load() {
            connect(with: creds)
        } else {
            phase = .needsAuth
        }
    }

    #if DEBUG
    /// UI-test entry: wipe every bit of per-user local state so each test
    /// run starts from a clean slate, then consume seeded credentials from
    /// `launchEnvironment` (populated by the XCUITest harness after it
    /// registers a throwaway user on the real server). Skips the
    /// AuthView entirely and goes straight into `connect(with:)` so the
    /// test can start tapping UI immediately on launch.
    ///
    /// Never runs in release builds — guarded by `#if DEBUG` AND the
    /// explicit `WALKER_UITEST=1` env flag.
    private func testSeedBootstrap() {
        // Hard reset: full keychain wipe (not `clearSession` which
        // preserves username/deviceId — we need those overwritten per
        // test to avoid previous-run bleed-through).
        credentialStore.clear()
        persistenceController.messageCache.clearAll()
        persistenceController.clearLocationHistory()

        let defaults = UserDefaults.standard
        // VM caches + outgoing queue + every `chat.lastRead.*` marker.
        let staticKeys = [
            "GroupsViewModel.myGroups.v1",
            "ContactsViewModel.contacts.v1",
            "DirectChatsViewModel.conversations.v1",
            "outgoingQueue.v1",
            "user_color",
            "device_color",
            "device_name",
        ]
        for key in staticKeys { defaults.removeObject(forKey: key) }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("chat.lastRead.") {
            defaults.removeObject(forKey: key)
        }

        let env = ProcessInfo.processInfo.environment
        guard let token = env["WALKER_SEED_TOKEN"],
              let userId = env["WALKER_SEED_USER_ID"],
              let deviceId = env["WALKER_SEED_DEVICE_ID"],
              let deviceName = env["WALKER_SEED_DEVICE_NAME"],
              let username = env["WALKER_SEED_USERNAME"] else {
            logger.error("WALKER_UITEST=1 but seed env vars missing — falling back to auth")
            phase = .needsAuth
            return
        }

        let seeded = StoredCredentials(
            userId: userId, username: username,
            deviceId: deviceId, deviceName: deviceName, token: token
        )
        credentialStore.save(seeded)

        // Optional: seed per-chat read markers *after* the UserDefaults
        // wipe above, so tests can exercise the "reopen with existing
        // marker" path. Value is a JSON map:
        //   { "<groupId>": { "messageId": "<id>", "createdAt": "<iso8601>" }, ... }
        if let raw = env["WALKER_SEED_GROUP_MARKERS"],
           let jsonData = raw.data(using: .utf8),
           let map = try? JSONSerialization.jsonObject(with: jsonData) as? [String: [String: String]] {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            for (groupId, entry) in map {
                guard let messageId = entry["messageId"],
                      let createdAtStr = entry["createdAt"],
                      let createdAt = iso.date(from: createdAtStr) ?? isoPlain.date(from: createdAtStr) else {
                    continue
                }
                ChatReadState.setLastReadGroup(groupId, LastReadMarker(
                    messageId: messageId, createdAt: createdAt
                ))
            }
        }

        // Optional: pre-seed CoreData group-message cache so a test can
        // exercise the warm-cache reopen path — where the VM's init
        // hydrates a *stale* snapshot (old messages the user already
        // read) while the server has newer unread messages that haven't
        // been fetched yet. Without this, every XCUITest starts from an
        // empty cache and the bug where warm-cache opens anchor to the
        // newest cached row (not the first unread on the server) is
        // invisible. JSON shape:
        //   { "<groupId>": [
        //       { "authorUserId": "...", "authorName": "...",
        //         "message": "...", "createdAt": "<iso8601>" }, ...
        //     ], ... }
        if let raw = env["WALKER_SEED_GROUP_MESSAGES"],
           let jsonData = raw.data(using: .utf8),
           let map = try? JSONSerialization.jsonObject(with: jsonData) as? [String: [[String: Any]]] {
            for (groupId, rows) in map {
                var dtos: [GroupMessageDTO] = []
                for row in rows {
                    guard let authorUserId = row["authorUserId"] as? String,
                          let message = row["message"] as? String,
                          let createdAtStr = row["createdAt"] as? String else { continue }
                    dtos.append(GroupMessageDTO(
                        groupId: groupId,
                        authorUserId: authorUserId,
                        authorName: row["authorName"] as? String,
                        message: message,
                        createdAt: createdAtStr
                    ))
                }
                if !dtos.isEmpty {
                    persistenceController.messageCache.upsertGroup(dtos, groupId: groupId)
                }
            }
        }

        connect(with: seeded)
    }
    #endif

    /// Open the WS with the given token, wire up services, and flip to
    /// authenticated state. Also subscribes to authExpired so a 410 from
    /// the server (stale token / wiped DB) drops us back to the auth
    /// screen after nuking every local cache — otherwise the next
    /// signup would inherit stale groups / contacts / messages that
    /// belong to a userId the server has never heard of.
    private func connect(with creds: StoredCredentials) {
        let client = WebSocketClient(token: creds.token)
        let sender = MessageSender(wsClient: client, messageCache: persistenceController.messageCache)
        let handler = MessageHandler(wsClient: client)
        let locService = LocationService()
        let recService = LocationRecordingService(
            locationService: locService,
            messageSender: sender,
            persistenceController: persistenceController,
            locationViewModel: locationViewModel
        )

        // Wire the sender into LocationViewModel so ad-hoc pins
        // (Contacts → View on map) can open a live push stream for a
        // device and have it survive reconnects.
        locationViewModel.attach(messageSender: sender)

        authExpiredCancellable = client.$authExpired
            .filter { $0 }
            .first()
            .sink { _ in
                logger.warning("WS 410 — session gone, wiping local state and returning to auth screen")
                LocalStateCleaner(
                    credentialStore: credentialStore,
                    persistenceController: persistenceController
                ).wipeSession()
                DispatchQueue.main.async {
                    self.wsClient = nil
                    self.messageSender = nil
                    self.messageHandler = nil
                    self.locationService = nil
                    self.locationRecordingService = nil
                    self.phase = .needsAuth
                }
            }

        client.connect()

        // Push any locally-saved device name on connect so the server row
        // reflects the user's last rename. Color is no longer a device
        // attribute post-refactor.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let savedName = UserDefaults.standard.string(forKey: "device_name") ?? ""
            if !savedName.isEmpty {
                sender.updateDeviceName(name: savedName)
            }
        }

        DispatchQueue.main.async {
            self.wsClient = client
            self.messageSender = sender
            self.messageHandler = handler
            self.locationService = locService
            self.locationRecordingService = recService
            self.phase = .authenticated(creds)
        }
    }
}
