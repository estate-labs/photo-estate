import Photos
import SwiftUI

/// Calm, plain-English Sharing & Privacy setup sheet: lets a member pick one of the four upload postures
/// (starting with pure on-device Private by default, which needs zero Photo Library permission) and their
/// default home scope (`Mine` vs `Everyone`). Auto-presented once on a fresh install (never on an update,
/// which preserves prior choices), and always reachable from the profile menu or Inbox.
struct OnboardingView: View {
    static let doneKey = "gate.onboardingDone"

    @ObservedObject private var gate = GateModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var policy: UploadPolicy
    @State private var defaultScope: String
    @State private var saving = false

    /// Captured once at launch before `GateModel.refresh()` writes state, so a fresh install is cleanly
    /// distinguished from an update over an existing install (which preserves what the user chose before).
    private static let freshAtLaunch: Bool = {
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return false }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined else { return false }
        guard UserDefaults.standard.data(forKey: "gate.me") == nil else { return false }
        let gate = GateStore.read()
        return gate.member == nil && !gate.told
    }()

    init() {
        let me = GateModel.shared.me
        _policy = State(initialValue: me?.policy ?? .manual)
        _defaultScope = State(initialValue: me?.defaultScope ?? (me?.role == "sysadmin" ? "everyone" : "mine"))
    }

    static func shouldAutoPresent(me: GateModel.Me?) -> Bool {
        guard me != nil, freshAtLaunch else { return false }
        return !UserDefaults.standard.bool(forKey: doneKey)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your photos stay yours")
                            .font(.title(28, .bold))
                        Text("Nothing leaves this \(Estate.deviceName) until you say so. Choose how you want to share with the family — you can change this anytime.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 10) {
                        postureCard(
                            .manual,
                            icon: "lock.shield",
                            title: "Private by default",
                            badge: "No full-library access needed",
                            detail: "Nothing is uploaded automatically. Pick only the photos you want to share whenever you like."
                        )
                        postureCard(
                            .review,
                            icon: "tray.full",
                            title: "Review every batch",
                            badge: nil,
                            detail: "New photos wait in your Inbox for you to look over before anything is shared."
                        )
                        postureCard(
                            .review_flagged,
                            icon: "text.viewfinder",
                            title: "Auto Safe (flag private)",
                            badge: nil,
                            detail: "Screenshots, receipts, and documents wait for your review; other photos share automatically."
                        )
                        postureCard(
                            .everything,
                            icon: "photo.on.rectangle.angled",
                            title: "Share everything",
                            badge: nil,
                            detail: "Every new photo on this \(Estate.deviceName) joins the family library automatically."
                        )
                    }

                    if gate.members.count > 1 {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("LIBRARY OPENS TO")
                                .font(.caption2.weight(.semibold))
                                .kerning(1)
                                .foregroundStyle(.secondary)
                            Picker("Opens to", selection: $defaultScope) {
                                Text("Mine").tag("mine")
                                Text("Everyone").tag("everyone")
                            }
                            .pickerStyle(.segmented)
                            Text(defaultScope == "mine"
                                 ? "Opens to your own photos first; switch to Everyone in one tap."
                                 : "Opens to the whole family library; switch to Mine in one tap.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 4)
                    }

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.shield")
                            .foregroundStyle(Color.sun)
                            .font(.callout)
                            .padding(.top, 1)
                        Text("Photos you don't share stay on this \(Estate.deviceName) only. Photo Estate never keeps a separate private copy on the server.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.well.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(20)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Color.paper)
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await save() }
                } label: {
                    Text(saving ? "Saving…" : "Save sharing posture")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .disabled(saving)
                .frame(maxWidth: 460)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") {
                        UserDefaults.standard.set(true, forKey: Self.doneKey)
                        dismiss()
                    }
                }
            }
        }
        .tint(.sun)
    }

    private func postureCard(_ value: UploadPolicy, icon: String, title: String, badge: String?, detail: String) -> some View {
        let selected = policy == value
        return Button {
            Haptics.tick()
            policy = value
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(selected ? Color.sun : Color.secondary)
                    .frame(width: 26)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.sun.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.sun)
                        }
                    }
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.sun : Color.secondary.opacity(0.45))
                    .padding(.top, 2)
            }
            .padding(14)
            .background(selected ? Color.sun.opacity(0.08) : Color.well.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? Color.sun : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func save() async {
        saving = true
        defer { saving = false }
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        await gate.setUploadPolicy(policy)
        if gate.members.count > 1 {
            await gate.setDefaultScope(defaultScope)
        }
        if policy != .manual, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await LocalPhotos.shared.requestAccess()
        }
        dismiss()
    }
}
