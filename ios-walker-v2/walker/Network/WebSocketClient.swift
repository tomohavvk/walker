import Foundation
import Combine
import os

final class WebSocketClient: NSObject, ObservableObject {
    @Published var lastReceivedMessage: String = ""
    /// True ONLY between the delegate's didOpenWithProtocol and
    /// didCloseWith/receive-error. The previous version flipped this true
    /// synchronously inside connect(), which lied about connectivity and
    /// caused the offline queue to stay empty (sends went into task.send
    /// and vanished) and the flush edge to never fire on reconnect.
    @Published var isConnected: Bool = false
    /// Flips true once the server replies to the WS handshake with 410 Gone
    /// — our signal that the cached token is irrecoverably stale (e.g. the
    /// server DB was wiped). WalkerApp observes this, purges Keychain and
    /// re-registers. Stays true forever for this instance; a fresh client
    /// is created after re-registration.
    @Published var authExpired: Bool = false

    private var webSocketTask: URLSessionWebSocketTask?
    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }()
    private var reconnectAttempt = 0
    /// Gate so a single disconnect doesn't schedule multiple reconnects
    /// (both `receiveMessage` failure AND `didCloseWith` delegate fire on
    /// the same drop). Cleared when the next connect attempt actually
    /// runs.
    private var reconnectPending = false
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "WebSocket")
    private let token: String

    init(token: String) {
        self.token = token
        super.init()
    }

    func connect() {
        guard let url = URLComponents(string: AppConfig.wsURL)?.url else {
            logger.error("Invalid WebSocket URL")
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        task.resume()
        logger.info("WebSocket connecting…")
        receiveMessage()
    }

    func disconnect() {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        setConnected(false)
    }

    func send(_ jsonString: String) {
        guard let task = webSocketTask else {
            logger.warning("WebSocket not connected, dropping frame")
            return
        }
        task.send(.string(jsonString)) { [weak self] error in
            if let error = error {
                self?.logger.error("Send error: \(error.localizedDescription)")
            }
        }
    }

    private func receiveMessage() {
        webSocketTask?.receive { [weak self] result in
            guard let self = self else { return }

            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    DispatchQueue.main.async { self.lastReceivedMessage = text }
                }
                self.receiveMessage()

            case .failure(let error):
                self.logger.error("Receive error: \(error.localizedDescription)")
                self.setConnected(false)
                self.scheduleReconnect()
            }
        }
    }

    private func setConnected(_ value: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isConnected != value { self.isConnected = value }
        }
    }

    private func scheduleReconnect() {
        if authExpired { return }
        if reconnectPending { return }   // dedupe — one reconnect per drop
        reconnectPending = true
        reconnectAttempt += 1
        let delay = min(
            AppConfig.wsReconnectBaseDelay * pow(2.0, Double(reconnectAttempt - 1)),
            AppConfig.wsReconnectMaxDelay
        )
        logger.info("Reconnecting in \(delay)s (attempt \(self.reconnectAttempt))")

        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reconnectPending = false
            self?.connect()
        }
    }
}

extension WebSocketClient: URLSessionTaskDelegate {
    /// Fires when the handshake HTTP response arrives. A non-101 status
    /// (notably 410 from our auth middleware for an unknown token) means
    /// we should stop trying and flag auth as expired.
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let http = task.response as? HTTPURLResponse, http.statusCode == 410 {
            logger.error("WS handshake 410 Gone — token stale")
            DispatchQueue.main.async { [weak self] in
                self?.authExpired = true
                self?.isConnected = false
            }
        }
    }
}

extension WebSocketClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        logger.info("WebSocket opened")
        reconnectAttempt = 0
        setConnected(true)
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        logger.info("WebSocket closed (code=\(closeCode.rawValue))")
        setConnected(false)
        scheduleReconnect()
    }
}
