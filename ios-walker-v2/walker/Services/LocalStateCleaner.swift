import Foundation
import os

/// Centralizes the "server says our identity is gone — wipe everything
/// locally" cleanup triggered by a 410 Gone on the WS handshake (DB
/// wipe / hard token invalidation).
///
/// Scope:
///  • CoreData: cached group + direct messages, location history
///  • UserDefaults: per-VM snapshot caches (groups / contacts / direct
///    chats), offline outgoing queue, color preferences
///  • Keychain: token + userId (via `CredentialStore.clearSession`)
///
/// Deliberately preserves:
///  • Keychain username / deviceId / deviceName — so the auth screen
///    can prefill and the device keeps its stable id across
///    re-registration
///  • UserDefaults `device_name` — mirrors the Keychain name and is
///    used to re-push `update_device_name` on next connect
struct LocalStateCleaner {
    let credentialStore: CredentialStore
    let persistenceController: PersistenceController

    private static let logger = Logger(subsystem: "com.tomohavvk.walker", category: "LocalStateCleaner")

    /// UserDefaults keys wiped on session reset. Sourced from the
    /// viewmodels / queue that own them — keep in sync when adding new
    /// persisted caches.
    private static let userDefaultsKeys: [String] = [
        "GroupsViewModel.myGroups.v1",
        "ContactsViewModel.contacts.v1",
        "DirectChatsViewModel.conversations.v1",
        "outgoingQueue.v1",
        "user_color",
        "device_color",
    ]

    func wipeSession() {
        Self.logger.warning("wiping local session state (410 recovery)")

        persistenceController.messageCache.clearAll()
        persistenceController.clearLocationHistory()

        let defaults = UserDefaults.standard
        for key in Self.userDefaultsKeys {
            defaults.removeObject(forKey: key)
        }

        credentialStore.clearSession()
    }
}
