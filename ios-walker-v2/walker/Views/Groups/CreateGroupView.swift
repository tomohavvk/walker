import SwiftUI

struct CreateGroupView: View {
    let messageSender: MessageSender
    let messageHandler: MessageHandler
    var onBack: () -> Void

    @StateObject private var viewModel: CreateGroupViewModel

    init(messageSender: MessageSender, messageHandler: MessageHandler, onBack: @escaping () -> Void) {
        self.messageSender = messageSender
        self.messageHandler = messageHandler
        self.onBack = onBack
        self._viewModel = StateObject(wrappedValue: CreateGroupViewModel(messageSender: messageSender))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Custom header
            HStack {
                Button("Cancel") { onBack() }
                    .foregroundStyle(Theme.accent)

                Spacer()

                Text("Create Group")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                Button("Create") {
                    viewModel.createGroup()
                    onBack()
                }
                .foregroundStyle(viewModel.isValid ? Theme.accent : Theme.textSecondary)
                .disabled(!viewModel.isValid)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Theme.backgroundSecondary)

            Theme.separator.frame(height: 0.5)

            ScrollView {
                VStack(spacing: 20) {
                    // Group Name
                    VStack(alignment: .leading, spacing: 8) {
                        Text("GROUP NAME")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        TextField("Name", text: $viewModel.name)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .onChange(of: viewModel.name) {
                                if viewModel.name.count > 128 {
                                    viewModel.name = String(viewModel.name.prefix(128))
                                }
                            }
                    }

                    // Description
                    VStack(alignment: .leading, spacing: 8) {
                        Text("DESCRIPTION")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)

                        TextField("Optional description", text: $viewModel.description)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .onChange(of: viewModel.description) {
                                if viewModel.description.count > 256 {
                                    viewModel.description = String(viewModel.description.prefix(256))
                                }
                            }
                    }

                    // Public toggle
                    VStack(spacing: 12) {
                        HStack {
                            Text("Public Group")
                                .foregroundStyle(Theme.textPrimary)
                            Spacer()
                            Toggle("", isOn: $viewModel.isPublic)
                                .tint(Theme.accentGreen)
                                .labelsHidden()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Theme.backgroundInput)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        if viewModel.isPublic {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    TextField("Public ID", text: $viewModel.publicId)
                                        .foregroundStyle(Theme.textPrimary)
                                        .autocorrectionDisabled()
                                        .textInputAutocapitalization(.never)
                                        .onChange(of: viewModel.publicId) {
                                            viewModel.publicId = viewModel.publicId.replacingOccurrences(of: " ", with: "")
                                            if viewModel.publicId.count > 32 {
                                                viewModel.publicId = String(viewModel.publicId.prefix(32))
                                            }
                                            // Immediate spinner: the VM's debounce on
                                            // $publicId delays the actual availability
                                            // request, but we want inline feedback as
                                            // soon as the user hits the 5-char threshold
                                            // so a stale checkmark from a previous value
                                            // doesn't mislead them while they're typing.
                                            viewModel.isCheckingPublicId = viewModel.publicId.count >= 5
                                        }
                                    publicIdAvailabilityIcon
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Theme.backgroundInput)
                                .clipShape(RoundedRectangle(cornerRadius: 10))

                                Text("5–32 chars, no spaces")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
            }
        }
        .background(Theme.background)
        .onAppear {
            messageHandler.createGroupViewModel = viewModel
        }
        .onDisappear {
            messageHandler.createGroupViewModel = nil
        }
    }

    /// Mirrors AuthView.availabilityIcon — shows a spinner while the
    /// server check is in flight and a green check / red xmark once a
    /// result is back. Hidden below the 5-char minimum so the user isn't
    /// shown a "not available" signal for an obviously-too-short value.
    @ViewBuilder
    private var publicIdAvailabilityIcon: some View {
        if viewModel.publicId.count >= 5 {
            if viewModel.isCheckingPublicId {
                ProgressView().scaleEffect(0.7)
            } else {
                Image(systemName: viewModel.publicIdAvailable ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(viewModel.publicIdAvailable ? Theme.accentGreen : Theme.destructive)
            }
        }
    }
}
