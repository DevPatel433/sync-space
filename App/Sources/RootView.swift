import DesignSystem
import SwiftUI

struct RootView: View {
    @ObservedObject var model: RootModel

    var body: some View {
        switch model.state {
        case .launching:
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .signedOut:
            SignInView(viewModel: SignInViewModel(signIn: model.signIn(name:)))
        case .ready(let coordinator):
            MainView(coordinator: coordinator)
        case .failed(let message):
            EmptyStateView(title: "Something went wrong", message: message, systemImage: "exclamationmark.triangle")
                .overlay(alignment: .bottom) {
                    Button("Try Again") { Task { await model.retry() } }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, Theme.Spacing.xl)
                }
        }
    }
}

// MARK: - Sign in

@MainActor
final class SignInViewModel: ObservableObject {
    @Published var name = ""
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String?

    private let signIn: (String) async throws -> Void

    init(signIn: @escaping (String) async throws -> Void) { self.signIn = signIn }

    var canSubmit: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isWorking }

    func submit() async {
        guard canSubmit else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await signIn(name.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            errorMessage = "Couldn't sign in. Check your connection and that the server is running."
        }
    }
}

struct SignInView: View {
    @StateObject private var viewModel: SignInViewModel

    init(viewModel: @autoclosure @escaping () -> SignInViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.xl) {
            Spacer()
            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 56)).foregroundStyle(Theme.Palette.accent)
            VStack(spacing: Theme.Spacing.s) {
                Text("SyncSpace").font(.largeTitle.bold())
                Text("Plan together. Works offline.").foregroundStyle(.secondary)
            }
            TextField("Your name", text: $viewModel.name)
                .textFieldStyle(.roundedBorder)
                .textContentType(.name)
                .submitLabel(.go)
                .onSubmit { Task { await viewModel.submit() } }
                .accessibilityIdentifier("sign-in-name-field")
            if let message = viewModel.errorMessage {
                Text(message).font(.footnote).foregroundStyle(Theme.Palette.danger).multilineTextAlignment(.center)
            }
            Button {
                Task { await viewModel.submit() }
            } label: {
                Group { if viewModel.isWorking { ProgressView() } else { Text("Continue") } }.frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!viewModel.canSubmit)
            .accessibilityIdentifier("sign-in-button")
            Spacer()
        }
        .padding(Theme.Spacing.xl)
    }
}
