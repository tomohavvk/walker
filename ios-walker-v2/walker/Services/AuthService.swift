import Foundation
import os

struct AuthSignupResponse: Codable {
    let userId: String
    let token: String
    let deviceId: String
    let color: String?
}

enum AuthError: LocalizedError {
    case usernameTaken
    case deviceNameTaken
    case deviceOwnedByAnotherUser
    case invalidCredentials
    case network
    case server(String)

    var errorDescription: String? {
        switch self {
        case .usernameTaken: return "Username is already taken"
        case .deviceNameTaken: return "This device name is already in use on your account"
        case .deviceOwnedByAnotherUser: return "This device is registered to another account"
        case .invalidCredentials: return "Wrong username or password"
        case .network: return "Network error"
        case .server(let msg): return msg
        }
    }
}

/// HTTP auth client. Talks to /api/v1/auth/{check-username,signup,login}.
/// Responses come back snake_case; decoder converts to camelCase.
final class AuthService {
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "AuthService")
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    init(session: URLSession = .shared) {
        self.session = session
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; self.decoder = d
        let e = JSONEncoder(); e.keyEncodingStrategy = .convertToSnakeCase; self.encoder = e
    }

    func checkUsername(_ username: String) async throws -> Bool {
        struct Req: Encodable { let username: String }
        struct Resp: Decodable { let available: Bool }
        let (data, resp) = try await post(AppConfig.checkUsernameURL, body: Req(username: username))
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AuthError.network
        }
        return (try? decoder.decode(Resp.self, from: data))?.available ?? false
    }

    func signup(username: String, password: String, deviceId: String, deviceName: String) async throws -> AuthSignupResponse {
        struct Req: Encodable {
            let username: String; let password: String
            let deviceId: String; let deviceName: String
        }
        let (data, resp) = try await post(AppConfig.signupURL,
            body: Req(username: username, password: password, deviceId: deviceId, deviceName: deviceName))
        try Self.mapStatus(resp: resp, data: data, context: .signup)
        return try decoder.decode(AuthSignupResponse.self, from: data)
    }

    func login(username: String, password: String, deviceId: String, deviceName: String) async throws -> AuthSignupResponse {
        struct Req: Encodable {
            let username: String; let password: String
            let deviceId: String; let deviceName: String
        }
        let (data, resp) = try await post(AppConfig.loginURL,
            body: Req(username: username, password: password, deviceId: deviceId, deviceName: deviceName))
        try Self.mapStatus(resp: resp, data: data, context: .login)
        return try decoder.decode(AuthSignupResponse.self, from: data)
    }

    private enum Context { case signup, login }

    private static func mapStatus(resp: URLResponse, data: Data, context: Context) throws {
        guard let http = resp as? HTTPURLResponse else { throw AuthError.network }
        if (200..<300).contains(http.statusCode) { return }
        // Try to extract a server error code from the body for finer
        // disambiguation between "username taken" and "device name taken".
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = body?["code"] as? String ?? body?["error"] as? String ?? ""
        switch http.statusCode {
        case 401: throw AuthError.invalidCredentials
        case 409:
            let lower = code.lowercased()
            if lower.contains("username") { throw AuthError.usernameTaken }
            if lower.contains("device_name") || lower.contains("device name") { throw AuthError.deviceNameTaken }
            if lower.contains("device") { throw AuthError.deviceOwnedByAnotherUser }
            // Fall back by context: signup's most common 409 is username taken,
            // login's is device-name collision.
            switch context {
            case .signup: throw AuthError.usernameTaken
            case .login:  throw AuthError.deviceNameTaken
            }
        default:
            throw AuthError.server("HTTP \(http.statusCode)")
        }
    }

    private func post<T: Encodable>(_ urlString: String, body: T) async throws -> (Data, URLResponse) {
        guard let url = URL(string: urlString) else { throw AuthError.network }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(body)
        do {
            return try await session.data(for: req)
        } catch {
            logger.error("POST \(urlString) failed: \(error.localizedDescription)")
            throw AuthError.network
        }
    }
}
