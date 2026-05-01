import Foundation
import os

/// Persistent FIFO queue for user-intent messages that need to survive
/// a transient disconnect (or an app restart within that window).
/// Telemetry (location pings) and read-only queries bypass the queue —
/// only semantic user actions land here, so replaying them on reconnect
/// cannot produce spurious data or wasted round-trips.
final class OutgoingQueue {
    private let defaultsKey = "outgoingQueue.v1"
    private let serial = DispatchQueue(label: "com.tomohavvk.walker.outqueue")
    private let logger = Logger(subsystem: "com.tomohavvk.walker", category: "OutgoingQueue")
    private var frames: [String]

    init() {
        self.frames = (UserDefaults.standard.array(forKey: defaultsKey) as? [String]) ?? []
        if !frames.isEmpty {
            logger.info("restored \(self.frames.count) pending message(s) from previous session")
        }
    }

    /// Append a pre-encoded JSON frame and persist synchronously so a
    /// crash before the next flush doesn't drop the message.
    func enqueue(_ frame: String) {
        serial.sync {
            frames.append(frame)
            UserDefaults.standard.set(frames, forKey: defaultsKey)
        }
    }

    /// Drain the queue in FIFO order, handing each frame to `sink`.
    /// Frames are popped optimistically — URLSessionWebSocketTask has no
    /// per-message ack we can observe synchronously, so "handed to the
    /// transport while connected" is treated as delivered. Acceptable
    /// tradeoff for MVP; if the socket drops mid-flush, a few messages
    /// may be lost rather than retried.
    func flush(sink: (String) -> Void) {
        let snapshot: [String] = serial.sync {
            let out = frames
            frames.removeAll()
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return out
        }
        if !snapshot.isEmpty {
            logger.info("flushing \(snapshot.count) queued message(s)")
        }
        for f in snapshot { sink(f) }
    }

    var count: Int { serial.sync { frames.count } }
}
