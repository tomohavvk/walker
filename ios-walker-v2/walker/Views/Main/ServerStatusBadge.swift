import SwiftUI

/// Top-left debug pill: WS connection state + unsynced location count.
/// Recomputes the count on a 1s timer — cheap enough (single COUNT query
/// with a predicate on an indexed column) and avoids wiring a
/// NSFetchedResultsController just for a debug readout.
struct ServerStatusBadge: View {
    @ObservedObject var wsClient: WebSocketClient
    let persistenceController: PersistenceController

    @State private var unsyncedCount: Int = 0

    private let tick = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(wsClient.isConnected ? Color.green : Color.red)
                .frame(width: 8, height: 8)
            Text(wsClient.isConnected ? "WS" : "offline")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
            if unsyncedCount > 0 {
                Text("·")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("\(unsyncedCount) queued")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .onReceive(tick) { _ in
            unsyncedCount = persistenceController.unsyncedLocationsCount()
        }
        .onAppear {
            unsyncedCount = persistenceController.unsyncedLocationsCount()
        }
    }
}
