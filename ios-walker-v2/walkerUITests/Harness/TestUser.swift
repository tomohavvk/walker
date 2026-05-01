import Foundation

/// A synthetic identity for the app under test. With the mock WS server
/// in place there is no real backend to sign up against — the server
/// doesn't validate Bearer tokens, it just replies with whatever the
/// test scripted via ``MockWSServer/scenario``. All we need is a stable
/// set of ids that the app can write into its Keychain / CoreData at
/// launch (via `WALKER_SEED_*` env vars) so the authenticated UI
/// renders without running the real AuthView flow.
///
/// Purely local: no network, no teardown.
struct TestUser {
    let userId: String
    let username: String
    let deviceId: String
    let deviceName: String
    let token: String

    /// Invent a fresh identity. `label` is folded into the username
    /// purely as a human-readable tag when debugging a failing test
    /// (e.g. "a" vs "b" for a two-user scenario — currently unused by
    /// the mock path but kept so call sites don't churn).
    static func make(label: String = "u") -> TestUser {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return TestUser(
            userId: UUID().uuidString,
            username: "uitest_\(label)_\(suffix)",
            deviceId: UUID().uuidString,
            deviceName: "uitest-device-\(suffix)",
            token: "uitest-token-\(suffix)"
        )
    }
}

enum HarnessError: Error, CustomStringConvertible {
    case mockServerStartFailed(String)

    var description: String {
        switch self {
        case .mockServerStartFailed(let m): return "mock ws server failed to start: \(m)"
        }
    }
}
