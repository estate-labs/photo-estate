import SwiftUI

/// Shown instead of the library when the server refuses this phone with 403 (`photo_app.py`: door_state, ask_in):
/// ask to be let in, wait for the sysadmin to say yes (checking automatically), or see that access was turned off.
struct AccessView: View {
    let access: AccessInfo
    @ObservedObject private var sync = SyncEngine.shared
    @State private var name = ""
    @State private var sending = false
    @State private var checking = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var markProgress: Double {
        switch access.status {
        case .pending: 0.55
        case .unknown: access.canAsk ? 0.25 : 0.1
        case .revoked: 0.1
        }
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 18) {
                    EstateMark(progress: markProgress)
                        .frame(width: 150)
                        .padding(.bottom, 6)

                    Text(access.title)
                        .font(.title(24, .bold))
                        .multilineTextAlignment(.center)

                    Text(access.explanation)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    if access.canAsk {
                        VStack(spacing: 12) {
                            TextField("Your name", text: $name)
                                .textContentType(.name)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.send)
                                .focused($focused)
                                .onSubmit { if !trimmedName.isEmpty { Task { await ask() } } }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Color.well, in: RoundedRectangle(cornerRadius: 12))
                                .frame(maxWidth: 320)

                            Button { Task { await ask() } } label: {
                                HStack(spacing: 8) {
                                    if sending { ProgressView().controlSize(.small) }
                                    Text(sending ? "Asking…" : "Ask to be let in")
                                }
                                .frame(minWidth: 180)
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(trimmedName.isEmpty || sending)

                            Button("Already let in? Try again") { Task { await check() } }
                                .buttonStyle(.plain)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .disabled(sending || checking)
                                .padding(.top, 4)
                        }
                        .padding(.top, 6)
                    } else if access.status == .pending {
                        VStack(spacing: 10) {
                            Button { Task { await check() } } label: {
                                HStack(spacing: 8) {
                                    if checking { ProgressView().controlSize(.small) }
                                    Text(checking ? "Checking…" : "Check again")
                                }
                                .frame(minWidth: 160)
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(checking)

                            Text(sync.online ? "Checking automatically while this screen is open."
                                             : "Offline — will check again when your server can be reached.")
                                .font(.caption)
                                .foregroundStyle(sync.online ? Color.secondary : Color.sun)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.top, 6)
                    } else {
                        Button { Task { await check() } } label: {
                            HStack(spacing: 8) {
                                if checking { ProgressView().controlSize(.small) }
                                Text(checking ? "Checking…" : "Try again")
                            }
                            .frame(minWidth: 160)
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(checking)
                        .padding(.top, 6)
                    }

                    if let problem {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(Color.sun)
                            .multilineTextAlignment(.center)
                            .padding(.top, 4)
                    }

                    if let host = Server.baseURL.host(), !host.isEmpty {
                        Text(host)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 12)
                    }
                }
                .padding(36)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color.paper.ignoresSafeArea())
        .onAppear {
            if name.isEmpty && !access.name.isEmpty { name = access.name }
        }
        .onChange(of: access) { _, next in
            if name.isEmpty && !next.name.isEmpty { name = next.name }
        }
        .task(id: access.status) {
            guard access.status == .pending else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { continue }
                await sync.sync()
            }
        }
    }

    private func ask() async {
        guard !sending, !trimmedName.isEmpty else { return }
        focused = false
        sending = true
        problem = nil
        defer { sending = false }
        do {
            try await sync.requestAccess(name: trimmedName)
            Haptics.tap()
        } catch {
            problem = (error as? APIError)?.description ?? error.localizedDescription
        }
    }

    private func check() async {
        guard !checking else { return }
        checking = true
        problem = nil
        defer { checking = false }
        await sync.sync()
        if !sync.online {
            problem = "Can’t reach \(Server.baseURL.host() ?? "your server") right now."
        }
    }
}
