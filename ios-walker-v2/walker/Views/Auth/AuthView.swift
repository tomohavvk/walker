import SwiftUI

struct AuthView: View {
    @StateObject var viewModel: AuthViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Segmented tab bar — Реєстрація / Вхід
            Picker("", selection: $viewModel.mode) {
                Text("Sign Up").tag(AuthMode.signup)
                Text("Sign In").tag(AuthMode.login)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 16)

            ScrollView {
                VStack(spacing: 14) {
                    // Username
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Username")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)
                        HStack {
                            TextField("username", text: $viewModel.username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .foregroundStyle(Theme.textPrimary)
                            if viewModel.mode == .signup {
                                availabilityIcon
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Theme.backgroundInput)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        Text("3–20 chars: a–z, 0–9, _")
                            .font(.caption2).foregroundStyle(Theme.textSecondary)
                    }

                    // Password
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Password")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)
                        SecureField("at least 8 chars", text: $viewModel.password)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if viewModel.mode == .signup {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Confirm password")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textAccent)
                            SecureField("repeat password", text: $viewModel.passwordConfirm)
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(Theme.backgroundInput)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    // Device name (prefilled with UIDevice.current.name)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Device name")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textAccent)
                        TextField("device", text: $viewModel.deviceName)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Theme.backgroundInput)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if let err = viewModel.errorMessage {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.destructive)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    Button {
                        Task {
                            if viewModel.mode == .signup { await viewModel.submitSignup() }
                            else { await viewModel.submitLogin() }
                        }
                    } label: {
                        HStack {
                            if viewModel.isSubmitting { ProgressView().tint(.white) }
                            Text(viewModel.mode == .signup ? "Sign Up" : "Sign In")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(viewModel.canSubmit ? Theme.accent : Theme.textSecondary.opacity(0.3))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(!viewModel.canSubmit)
                }
                .padding(16)
            }
        }
        .background(Theme.background.ignoresSafeArea())
    }

    @ViewBuilder
    private var availabilityIcon: some View {
        if viewModel.isChecking {
            ProgressView().scaleEffect(0.7)
        } else if let available = viewModel.usernameAvailable {
            Image(systemName: available ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(available ? Theme.accentGreen : Theme.destructive)
        }
    }
}
