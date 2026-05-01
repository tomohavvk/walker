import Foundation

enum AppConfig {
    static let serverScheme = "ws"

    /// Production server address. UI tests override via
    /// `WALKER_SERVER_HOST` / `WALKER_SERVER_PORT` in the app's
    /// launchEnvironment so the app binary points at an in-process
    /// mock WS server on localhost. Guarded by `#if DEBUG` so a
    /// release build can never be tricked into talking to an
    /// attacker-controlled host via env vars.
    static var serverHost: String {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["WALKER_SERVER_HOST"] {
            return override
        }
        #endif
        return "92.118.77.33"
    }
    static var serverPort: Int {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["WALKER_SERVER_PORT"], let p = Int(s) {
            return p
        }
        #endif
        return 8080
    }

    static var baseURL: String {
        "\(serverScheme)://\(serverHost):\(serverPort)"
    }

    static var wsURL: String {
        "\(baseURL)/api/v1/ws"
    }

    static var httpBaseURL: String {
        "http://\(serverHost):\(serverPort)"
    }

    static var checkUsernameURL: String { "\(httpBaseURL)/api/v1/auth/check-username" }
    static var signupURL: String { "\(httpBaseURL)/api/v1/auth/signup" }
    static var loginURL: String { "\(httpBaseURL)/api/v1/auth/login" }

    // Location
    /// CoreLocation `distanceFilter` — min displacement between two
    /// delegate callbacks. Acts as an outer gate: CL silently drops
    /// samples closer than this to the previous *delivered* fix.
    static let locationDistanceFilter: Double = 5
    /// Within-batch spatial thinning in LocationRecordingService.
    /// Intentionally looser than `locationDistanceFilter` because at
    /// typical iPhone outdoor accuracy (~8-10m) a pedestrian moving
    /// 2-3 km/h only covers 0.5-0.8 m/s; a 5m in-batch threshold
    /// would throw away legitimate slow-walk points alongside the
    /// GPS jitter. 3m keeps the track dense while still collapsing
    /// stationary clusters to a single kept fix.
    static let locationBatchThinDistance: Double = 3
    /// Max `horizontalAccuracy` (68% confidence radius, meters) we
    /// accept into the recorded track. Bumped from 10 → 25 after
    /// field-testing showed median accuracy sits at ~9m — a tighter
    /// cutoff dropped every point whose radius nudged over on a
    /// cold-start fix, in a tunnel, under trees, or leaving a
    /// building, producing visible gaps on the polyline. 25m is
    /// still tight enough to stay off the wrong side of the street
    /// for typical urban walking/biking.
    static let locationAccuracyThreshold: Double = 25

    // MARK: - Stationary dwell detection
    //
    // GPS drift while the device is genuinely stationary (indoors, urban
    // canyon, basement) produces a swarm of fixes within ~5–30m of the
    // true position. None of them are individually filterable by
    // `locationDistanceFilter` or `locationBatchThinDistance` — drift
    // accumulates above any fixed inter-point threshold over time.
    // Strategy: detect when a sliding window of recent fixes is tight
    // enough to declare "stationary", then suppress recording until
    // movement carries us clearly away from the anchor for long enough
    // that a single outlier can't trigger a false exit.
    //
    // State is in-memory only — leaving and returning to the same spot
    // hours later is a fresh detection cycle, not a permanent blacklist.

    /// Sliding-window length used to evaluate "are recent fixes
    /// clustered?" (seconds). Long enough to gather several samples at
    /// the typical 1Hz CoreLocation cadence, short enough that a real
    /// pause-then-walk doesn't immediately enter stationary mode.
    static let stationaryDwellWindow: TimeInterval = 30
    /// Required samples inside the window before we'll consider
    /// declaring stationary. Below this we don't have enough evidence.
    static let stationaryDwellMinSamples = 5
    /// Max pairwise distance (meters) inside the window for the cluster
    /// to qualify as stationary. Roughly matches typical indoor /
    /// poor-GPS drift radius.
    static let stationaryDwellRadius: Double = 25
    /// Distance from the established anchor (meters) a fix must exceed
    /// to be considered a candidate exit from stationary state. Set
    /// noticeably higher than `stationaryDwellRadius` so normal drift
    /// can't trip exit by itself.
    static let stationaryExitDistance: Double = 40
    /// How long fixes must remain beyond `stationaryExitDistance`
    /// before we commit to leaving stationary state (seconds). Absorbs
    /// single-point outliers — if the next fix snaps back inside the
    /// radius, we revert to dwelling rather than emitting a phantom
    /// exit point.
    static let stationaryExitMinDuration: TimeInterval = 5

    static let polylineSplitDistance: Double = 200
    static let maxOverlayCount = 100
    static let memberCircleRadius: Double = 5
    /// Camera altitude (meters above ground) used when focusing the map
    /// on a specific device. Chosen to match the zoom level
    /// `MKUserTrackingMode.followWithHeading` settles at on iPhone, so
    /// centering on another device feels visually identical to tapping
    /// the native "follow me" button. Raise for wider view, lower for
    /// tighter zoom.
    static let deviceFocusCameraAltitude: Double = 500

    // Polling & debounce
    static let locationPollingInterval: TimeInterval = 5.0
    static let searchDebounceInterval: TimeInterval = 0.4
    static let publicIdDebounceInterval: TimeInterval = 0.3
    static let usernameDebounceInterval: TimeInterval = 0.4

    // WebSocket reconnect
    static let wsReconnectBaseDelay: TimeInterval = 1.0
    static let wsReconnectMaxDelay: TimeInterval = 60.0

    // Pagination
    static let defaultPageSize = 30
    /// Number of trailing (= oldest, in DESC-ordered `messages`) rows
    /// that trigger a `loadOlder()` prefetch via `.onAppear`. Tuned so
    /// the next page is in flight by the time the viewport has chewed
    /// through ~half of the currently loaded tail, masking network
    /// latency from the reader. Must be >= ~half a viewport worth of
    /// rows or the user hits "end of loaded history" before the fetch
    /// returns.
    static let prefetchThreshold = 15
    /// Ceiling on the initial `get_group_messages` / `get_direct_messages`
    /// fetch. When a chat has a large unread tail (user was away a
    /// while), we ask for `unreadCount + buffer` on the first page so
    /// the landing-on-firstUnread scroll can anchor to the true first
    /// unread instead of the oldest-of-the-newest-20. Capped to avoid a
    /// pathological one-shot fetch if `unreadCount` is in the thousands.
    static let groupChatMaxInitialFetch = 500

    // Keychain
    static let keychainTokenKey = "walker_device_token"
    static let keychainDeviceIdKey = "walker_device_id"
    static let keychainDeviceNameKey = "walker_device_name"
    static let keychainUserIdKey = "walker_user_id"
    static let keychainUsernameKey = "walker_username"
}
