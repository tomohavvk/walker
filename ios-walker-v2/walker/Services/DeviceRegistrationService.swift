import Foundation
import Security
import UIKit
import os

/// Shape of the locally-persisted auth identity. Everything except
/// `token` is kept across a 410-triggered clear so the login screen can
/// prefill the username and device fields.
struct StoredCredentials: Equatable {
    let userId: String
    let username: String
    let deviceId: String
    let deviceName: String
    let token: String
}

/// Keychain-backed credential store. Post-refactor identity is user-based
/// (username + password → token), but device identity (deviceId /
/// deviceName) is still persisted because the server ties a login to a
/// specific device row.
final class CredentialStore {
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "CredentialStore")

    /// Load a fully-populated credential set. Returns nil if any of the
    /// five fields is missing — callers must treat that as "needs auth".
    func load() -> StoredCredentials? {
        guard let userId = keychainRead(key: AppConfig.keychainUserIdKey),
              let username = keychainRead(key: AppConfig.keychainUsernameKey),
              let deviceId = keychainRead(key: AppConfig.keychainDeviceIdKey),
              let deviceName = keychainRead(key: AppConfig.keychainDeviceNameKey),
              let token = keychainRead(key: AppConfig.keychainTokenKey) else {
            return nil
        }
        return StoredCredentials(
            userId: userId, username: username,
            deviceId: deviceId, deviceName: deviceName, token: token
        )
    }

    func save(_ creds: StoredCredentials) {
        keychainWrite(key: AppConfig.keychainUserIdKey, value: creds.userId)
        keychainWrite(key: AppConfig.keychainUsernameKey, value: creds.username)
        keychainWrite(key: AppConfig.keychainDeviceIdKey, value: creds.deviceId)
        keychainWrite(key: AppConfig.keychainDeviceNameKey, value: creds.deviceName)
        keychainWrite(key: AppConfig.keychainTokenKey, value: creds.token)
    }

    /// Wipes everything. Use on explicit sign-out.
    func clear() {
        keychainDelete(key: AppConfig.keychainTokenKey)
        keychainDelete(key: AppConfig.keychainUserIdKey)
        keychainDelete(key: AppConfig.keychainUsernameKey)
        keychainDelete(key: AppConfig.keychainDeviceIdKey)
        keychainDelete(key: AppConfig.keychainDeviceNameKey)
    }

    /// Wipes only the token so the auth screen can prefill the rest.
    /// Used when the WS handshake returns 410 Gone.
    func clearToken() {
        keychainDelete(key: AppConfig.keychainTokenKey)
    }

    /// Wipes the token + userId — the server-side row for this userId
    /// is gone (DB wipe / hard invalidation) so keeping the old id
    /// would be a lie. Username + deviceId + deviceName stay so the
    /// auth screen can prefill and the device identity is preserved
    /// across the re-registration.
    func clearSession() {
        keychainDelete(key: AppConfig.keychainTokenKey)
        keychainDelete(key: AppConfig.keychainUserIdKey)
    }

    // MARK: - Device id bootstrap

    /// Return the stable device id, generating & persisting one if absent.
    /// Must run BEFORE signup/login so the HTTP body can carry it.
    func getOrCreateDeviceId() -> String {
        if let existing = keychainRead(key: AppConfig.keychainDeviceIdKey) {
            return existing
        }
        let generated = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        keychainWrite(key: AppConfig.keychainDeviceIdKey, value: generated)
        return generated
    }

    func readUsername() -> String? { keychainRead(key: AppConfig.keychainUsernameKey) }
    func readDeviceName() -> String? { keychainRead(key: AppConfig.keychainDeviceNameKey) }

    /// Persist a new device name locally. Server-side rename happens via
    /// the `update_device_name` WS frame — this keeps the on-device copy
    /// in sync so Settings reflects the change after a relaunch.
    func updateDeviceName(_ name: String) {
        keychainWrite(key: AppConfig.keychainDeviceNameKey, value: name)
    }

    // MARK: - Keychain primitives

    private func keychainWrite(key: String, value: String) {
        let data = value.data(using: .utf8)!
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String: data
        ]

        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }

    private func keychainDelete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func keychainRead(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
