import Foundation
import Combine
import UIKit
import os

enum AuthMode { case signup, login }

@MainActor
final class AuthViewModel: ObservableObject {
    @Published var mode: AuthMode = .signup
    @Published var username: String = ""
    @Published var password: String = ""
    @Published var passwordConfirm: String = ""
    @Published var deviceName: String = ""

    @Published var isChecking: Bool = false
    @Published var usernameAvailable: Bool? = nil
    @Published var errorMessage: String? = nil
    @Published var isSubmitting: Bool = false

    private let authService: AuthService
    private let credentialStore: CredentialStore
    private let onAuthenticated: (StoredCredentials) -> Void
    private var cancellables = Set<AnyCancellable>()
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "AuthViewModel")

    /// Username validation regex matches server: lowercase letters, digits,
    /// underscore, 3–20 chars.
    static let usernameRegex = try! NSRegularExpression(pattern: "^[a-z0-9_]{3,20}$")

    init(authService: AuthService = AuthService(),
         credentialStore: CredentialStore,
         prefillUsername: String? = nil,
         prefillDeviceName: String? = nil,
         onAuthenticated: @escaping (StoredCredentials) -> Void) {
        self.authService = authService
        self.credentialStore = credentialStore
        self.onAuthenticated = onAuthenticated
        self.username = prefillUsername ?? ""
        self.deviceName = prefillDeviceName ?? UIDevice.current.name

        // Debounced username availability check — only runs in signup mode
        // and only when the pattern is valid.
        $username
            .combineLatest($mode)
            .debounce(for: .seconds(AppConfig.usernameDebounceInterval), scheduler: RunLoop.main)
            .removeDuplicates(by: { $0 == $1 })
            .sink { [weak self] (name, mode) in
                guard let self else { return }
                guard mode == .signup else {
                    self.usernameAvailable = nil; self.isChecking = false; return
                }
                let norm = name.lowercased()
                guard Self.isValidUsername(norm) else {
                    self.usernameAvailable = nil; self.isChecking = false; return
                }
                Task { await self.runCheck(norm) }
            }
            .store(in: &cancellables)
    }

    static func isValidUsername(_ s: String) -> Bool {
        let range = NSRange(s.startIndex..., in: s)
        return usernameRegex.firstMatch(in: s, range: range) != nil
    }

    private func runCheck(_ username: String) async {
        isChecking = true
        defer { isChecking = false }
        do {
            let available = try await authService.checkUsername(username)
            // Guard against stale response if the user kept typing.
            if username == self.username.lowercased() {
                self.usernameAvailable = available
            }
        } catch {
            self.usernameAvailable = nil
        }
    }

    var canSubmit: Bool {
        guard !isSubmitting else { return false }
        let norm = username.lowercased()
        guard Self.isValidUsername(norm) else { return false }
        guard password.count >= 8 else { return false }
        guard !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch mode {
        case .signup:
            guard password == passwordConfirm else { return false }
            if usernameAvailable == false { return false }
            return true
        case .login:
            return true
        }
    }

    func submitSignup() async {
        errorMessage = nil
        let norm = username.lowercased()
        guard Self.isValidUsername(norm) else {
            errorMessage = "Username must be 3–20 chars of a–z, 0–9, _"; return
        }
        guard password.count >= 8 else { errorMessage = "Password must be at least 8 chars"; return }
        guard password == passwordConfirm else { errorMessage = "Passwords don't match"; return }
        let trimmedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDevice.isEmpty else { errorMessage = "Device name required"; return }

        isSubmitting = true
        defer { isSubmitting = false }
        let deviceId = credentialStore.getOrCreateDeviceId()
        do {
            let resp = try await authService.signup(
                username: norm, password: password, deviceId: deviceId, deviceName: trimmedDevice
            )
            let creds = StoredCredentials(
                userId: resp.userId, username: norm,
                deviceId: resp.deviceId, deviceName: trimmedDevice, token: resp.token
            )
            credentialStore.save(creds)
            if let color = resp.color, !color.isEmpty {
                UserDefaults.standard.set(color, forKey: "user_color")
            }
            onAuthenticated(creds)
        } catch let err as AuthError {
            errorMessage = err.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func submitLogin() async {
        errorMessage = nil
        let norm = username.lowercased()
        guard Self.isValidUsername(norm) else {
            errorMessage = "Enter a valid username"; return
        }
        guard password.count >= 8 else { errorMessage = "Password must be at least 8 chars"; return }
        let trimmedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDevice.isEmpty else { errorMessage = "Device name required"; return }

        isSubmitting = true
        defer { isSubmitting = false }
        let deviceId = credentialStore.getOrCreateDeviceId()
        do {
            let resp = try await authService.login(
                username: norm, password: password, deviceId: deviceId, deviceName: trimmedDevice
            )
            let creds = StoredCredentials(
                userId: resp.userId, username: norm,
                deviceId: resp.deviceId, deviceName: trimmedDevice, token: resp.token
            )
            credentialStore.save(creds)
            if let color = resp.color, !color.isEmpty {
                UserDefaults.standard.set(color, forKey: "user_color")
            }
            onAuthenticated(creds)
        } catch let err as AuthError {
            errorMessage = err.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
