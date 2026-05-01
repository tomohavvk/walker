import SwiftUI

struct ContentView: View {
    let wsClient: WebSocketClient
    let messageSender: MessageSender
    let messageHandler: MessageHandler
    let locationService: LocationService
    let locationRecordingService: LocationRecordingService
    let persistenceController: PersistenceController
    let userId: String
    let deviceId: String

    @ObservedObject var locationViewModel: LocationViewModel
    @StateObject private var groupsViewModel: GroupsViewModel
    @StateObject private var directChatsViewModel: DirectChatsViewModel
    @StateObject private var contactsViewModel: ContactsViewModel

    @State private var sheetOffset: CGFloat = 0
    @State private var expanded: Bool = false
    @State private var isInChat: Bool = false

    private let collapsedHeight: CGFloat = 68
    private let cornerRadius: CGFloat = 16

    init(
        wsClient: WebSocketClient,
        messageSender: MessageSender,
        messageHandler: MessageHandler,
        locationService: LocationService,
        locationRecordingService: LocationRecordingService,
        persistenceController: PersistenceController,
        userId: String,
        deviceId: String,
        locationViewModel: LocationViewModel
    ) {
        self.wsClient = wsClient
        self.messageSender = messageSender
        self.messageHandler = messageHandler
        self.locationService = locationService
        self.locationRecordingService = locationRecordingService
        self.persistenceController = persistenceController
        self.userId = userId
        self.deviceId = deviceId
        self.locationViewModel = locationViewModel
        self._groupsViewModel = StateObject(wrappedValue: GroupsViewModel(messageSender: messageSender))
        self._directChatsViewModel = StateObject(wrappedValue: DirectChatsViewModel(messageSender: messageSender))
        self._contactsViewModel = StateObject(wrappedValue: ContactsViewModel(messageSender: messageSender))
    }

    var body: some View {
        ZStack {
            MapView(
                locationViewModel: locationViewModel,
                persistenceController: persistenceController,
                messageSender: messageSender
            )
            .ignoresSafeArea()

            // Debug-only server status badge — top-leading, under the
            // safe area. Shows WS connection state + count of rows
            // still `isSynced=false` in CoreData so we can eyeball
            // whether the recorder is draining on reconnect.
            ServerStatusBadge(
                wsClient: wsClient,
                persistenceController: persistenceController
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, 4)
            .padding(.leading, 10)

            // +/– zoom controls — right edge, below compass/tracking button
            VStack(spacing: 8) {
                Button {
                    locationViewModel.pendingZoom = .zoomIn
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                }
                Button {
                    locationViewModel.pendingZoom = .zoomOut
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .foregroundStyle(.primary)
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.leading, 10)

            VStack(spacing: 0) {
                Spacer()

                VStack(spacing: 0) {
                    Capsule()
                        .fill(Color.white.opacity(0.3))
                        .frame(width: 36, height: 5)
                        .padding(.top, 8)
                        .padding(.bottom, 6)

                    GroupsSheetView(
                        groupsViewModel: groupsViewModel,
                        directChatsViewModel: directChatsViewModel,
                        contactsViewModel: contactsViewModel,
                        locationViewModel: locationViewModel,
                        messageSender: messageSender,
                        messageHandler: messageHandler,
                        persistenceController: persistenceController,
                        userId: userId,
                        deviceId: deviceId,
                        expanded: $expanded,
                        isInChat: $isInChat
                    )
                }
                .frame(height: expanded ? nil : collapsedHeight)
                .frame(maxHeight: expanded ? .infinity : collapsedHeight)
                .background(
                    UnevenRoundedRectangle(
                        topLeadingRadius: cornerRadius,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: cornerRadius
                    )
                    .fill(Theme.background)
                    .ignoresSafeArea(edges: .bottom)
                )
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            sheetOffset = -value.translation.height
                        }
                        .onEnded { value in
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                if value.translation.height < -80 {
                                    expanded = true
                                } else if value.translation.height > 80 {
                                    expanded = false
                                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                }
                                sheetOffset = 0
                            }
                        }
                )
            }
        }
        // Keep the whole scene put when the keyboard rises — the chat
        // views take over keyboard tracking themselves via KeyboardObserver,
        // which reads UIKit's keyboard curve+duration verbatim. Without
        // this, SwiftUI's auto-avoidance would additionally shove the
        // entire ZStack up on its own timing, compounding with the
        // in-chat input's manual bottom padding and producing a visible
        // trail between the input bar and the keyboard.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: expanded)
        .onChange(of: expanded) {
            if !expanded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        .onAppear {
            messageHandler.groupsViewModel = groupsViewModel
            messageHandler.locationViewModel = locationViewModel
            messageHandler.directChatsViewModel = directChatsViewModel
            messageHandler.contactsViewModel = contactsViewModel
            messageHandler.currentUserId = userId
            messageHandler.currentDeviceId = deviceId

            locationService.requestPermissions()
            locationService.startUpdating()
            groupsViewModel.refreshGroups()
            directChatsViewModel.refresh()
            contactsViewModel.refresh()
        }
    }
}
