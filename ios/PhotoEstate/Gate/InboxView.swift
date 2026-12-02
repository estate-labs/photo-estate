import Photos
import PhotosUI
import SwiftUI

/// Reusable zero-permission `PhotosPicker` trigger: lets any member pick photos from this iPhone to share
/// with the family without granting full Photo Library access. Uses `photoLibrary: .shared()` only when full
/// access was already granted (so Live Photos and asset metadata carry across seamlessly).
struct SharePickedRow: View {
    @ObservedObject private var gate = GateModel.shared
    @ObservedObject private var local = LocalPhotos.shared
    @ObservedObject private var uploader = ForegroundUploader.shared
    @State private var selection: [PhotosPickerItem] = []
    @State private var pending: [PhotosPickerItem] = []
    @State private var asking = false

    var title = "Share photos from this iPhone"
    var subtitle: String? = nil

    var body: some View {
        Group {
            if local.allowed {
                PhotosPicker(selection: $selection, maxSelectionCount: 50, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                    label
                }
            } else {
                PhotosPicker(selection: $selection, maxSelectionCount: 50, matching: .any(of: [.images, .videos])) {
                    label
                }
            }
        }
        .disabled(uploader.running)
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            if gate.state.told {
                uploader.sendPicked(items)
            } else {
                pending = items
                asking = true
            }
        }
        .alert("Before you share", isPresented: $asking) {
            Button("Share") {
                gate.markTold()
                let items = pending
                pending = []
                uploader.sendPicked(items)
            }
            Button("Not yet", role: .cancel) { pending = [] }
        } message: {
            Text("Shared photos become part of the family estate. You can withdraw one from view later, but not erase it.")
        }
    }

    private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: "photo.badge.plus")
                .font(.title3)
                .foregroundStyle(Color.sun)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(uploader.running ? "Sending photos…" : title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The Inbox tab: what waits for this member to decide, in one list. The phone's own batches (photos to look
/// over before they are shared: the phone gate, PhoneGate.swift), the mini's items (`GET /api/inbox`), each
/// opening the page that decides it (a question opens here, natively: QuestionsView.swift), and the older photos
/// offered a chunk at a time.
struct InboxView: View {
    @ObservedObject private var gate = GateModel.shared
    @ObservedObject private var uploader = ForegroundUploader.shared
    @State private var showPosture = false

    var body: some View {
        NavigationStack {
            List {
                if let me = gate.me {
                    Section {
                        LabeledContent("You are", value: me.name)
                        Text(me.policyText).font(.footnote).foregroundStyle(.secondary)
                        Button("Change sharing posture…") { showPosture = true }
                    }
                }
                if gate.me != nil || !gate.state.batches.isEmpty {
                    Section {
                        SharePickedRow(
                            subtitle: gate.isManual
                                ? "Pick photos or videos to share — nothing else leaves this iPhone."
                                : "Pick specific photos or videos to share right now."
                        )
                        if gate.batchesNew && gate.state.batches.isEmpty {
                            Text("Nothing to look over. New photos come here before anything is shared.").foregroundStyle(.secondary)
                        }
                        ForEach(gate.state.batches.reversed()) { b in
                            NavigationLink { ReviewView(batchID: b.id) } label: { BatchRow(batch: b) }
                        }
                        if let w = gate.working { Label(w, systemImage: "hourglass").foregroundStyle(.secondary) }
                        if uploader.running || uploader.total > 0 {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(uploader.status).font(.footnote).foregroundStyle(.secondary)
                                if uploader.running && uploader.total > 0 {
                                    ProgressView(value: Double(uploader.sent + uploader.skipped + uploader.kept + uploader.failed),
                                                 total: Double(max(uploader.total, 1)))
                                }
                            }
                        }
                    } header: { Text("On this iPhone") } footer: {
                        if let p = gate.problem { Text(p) }
                    }
                }
                Section("From your library") {
                    if gate.items.isEmpty { Text("Nothing waiting for you.").foregroundStyle(.secondary) }
                    ForEach(gate.items) { item in
                        NavigationLink {
                            if let g = item.group {
                                QuestionsView(group: g) { gate.done(item) }       // answered here, on the phone
                            } else {
                                page(item).onAppear { gate.opened(item) }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.kindText.uppercased()).font(.caption2.weight(.semibold)).kerning(1).foregroundStyle(Color.sun)
                                Text(item.title)
                                if let w = item.when { Text(w.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if gate.batchesNew && !gate.chunks.isEmpty {
                    Section {
                        ForEach(gate.chunks) { c in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title).font(.title(17))
                                    Text("\(c.ids.count) photo\(c.ids.count == 1 ? "" : "s")").font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Skip") { gate.skip(c) }.buttonStyle(.borderless).foregroundStyle(.secondary)
                                Button("Share…") { Task { await gate.share(c) } }.buttonStyle(.borderless).fontWeight(.semibold)
                                    .padding(.leading, 12)
                            }
                        }
                    } header: { Text("Older photos") } footer: {
                        Text("Photos taken before you joined are offered a year at a time. Share… puts them here to look over first; Skip leaves them on this iPhone and offers them no more.")
                    }
                }
                if gate.gated && (gate.batchesNew || !gate.state.optedOut.isEmpty) {
                    Section {
                        NavigationLink { KeptBackView() } label: {
                            LabeledContent("Kept back on this iPhone", value: "\(gate.state.optedOut.count)")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.paper)
            .navigationTitle("Inbox")
            .refreshable { await gate.refresh() }
            .sheet(isPresented: $showPosture) { OnboardingView() }
        }
        .tint(.sun)
    }

    private func page(_ item: GateModel.Item) -> some View {
        let url = URL(string: item.opens ?? "/inbox", relativeTo: Server.baseURL)?.absoluteURL ?? Server.baseURL
        return WebView(url: url).ignoresSafeArea(edges: .bottom)
            .navigationTitle(item.kindText).navigationBarTitleDisplayMode(.inline)
    }
}

private struct BatchRow: View {
    let batch: UploadBatch

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: -14) {
                ForEach(batch.assets.prefix(3), id: \.self) { id in
                    LocalThumb(id: id).frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.paper, lineWidth: 2))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("TO LOOK OVER").font(.caption2.weight(.semibold)).kerning(1).foregroundStyle(Color.sun)
                Text(batch.title)
                Text(batch.marked.isEmpty ? "Nothing sent yet" : "\(batch.marked.count) kept back so far").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// One batch, reviewed in either opt-out ("Share all, tap to keep back") or opt-in ("Keep all, tap to share")
/// mode, with full-screen zoom preview on any photo before deciding.
struct ReviewView: View {
    let batchID: String
    @ObservedObject private var gate = GateModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var asking = false
    @State private var optInMode = false
    @State private var inspecting: InspectPhoto?

    private struct InspectPhoto: Identifiable { let id: String }

    private var batch: UploadBatch? { gate.state.batches.first { $0.id == batchID } }

    var body: some View {
        Group {
            if let b = batch {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Review mode", selection: Binding(
                            get: { optInMode },
                            set: { newMode in
                                optInMode = newMode
                                Haptics.tick()
                                gate.markAll(b.id, kept: newMode)
                            }
                        )) {
                            Text("Share all · tap to keep").tag(false)
                            Text("Keep all · tap to share").tag(true)
                        }
                        .pickerStyle(.segmented)

                        Text(reviewNote(b))
                            .font(.callout).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 4)], spacing: 4) {
                            ForEach(b.assets, id: \.self) { id in
                                ZStack(alignment: .topLeading) {
                                    Button { Haptics.tick(); gate.toggle(id, in: b.id) } label: { cell(id, b) }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(b.marked.contains(id) ? "Kept back" : "Shared")
                                        .accessibilityHint(b.flagged[id] ?? "")
                                        .contextMenu {
                                            Button("Inspect full screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                                                inspecting = InspectPhoto(id: id)
                                            }
                                            Button(b.marked.contains(id) ? "Share with family" : "Keep on this iPhone",
                                                   systemImage: b.marked.contains(id) ? "checkmark.circle" : "eye.slash") {
                                                gate.toggle(id, in: b.id)
                                            }
                                        }
                                    Button {
                                        inspecting = InspectPhoto(id: id)
                                    } label: {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(6)
                                            .background(.black.opacity(0.55), in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .padding(5)
                                    .accessibilityLabel("Inspect full screen")
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .safeAreaInset(edge: .bottom) {
                    Button {
                        if b.sharing == 0 || gate.state.told { go(b) } else { asking = true }
                    } label: {
                        Text(ctaTitle(b))
                            .fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.glassProminent).padding(16).disabled(gate.working != nil)
                }
                .navigationTitle(b.title).navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    optInMode = !b.assets.isEmpty && b.marked.count == b.assets.count
                }
                .fullScreenCover(item: $inspecting) { item in
                    ReviewZoomView(batchID: b.id, initialID: item.id)
                }
                .alert("Before you share", isPresented: $asking) {
                    Button("Share") { go(b) }
                    Button("Not yet", role: .cancel) {}
                } message: {
                    Text("Shared photos become part of the family estate. You can withdraw one from view later, but not erase it.")
                }
            } else {
                ContentUnavailableView("Done", systemImage: "checkmark.circle", description: Text("This batch has been reviewed."))
            }
        }
        .background(Color.paper)
    }

    private func reviewNote(_ b: UploadBatch) -> String {
        if optInMode {
            return "Everything here stays private on this iPhone unless you tap it to share. Tap the expand icon on any photo to inspect it full screen."
        }
        if gate.state.told && gate.state.policy == .review_flagged {
            return "These may be private (a screenshot, a document, text). Everything else was shared. Tap a photo to keep it back."
        }
        return "Everything here is shared with the family unless you tap it to keep it back. What you keep back stays on this iPhone and is never sent."
    }

    private func ctaTitle(_ b: UploadBatch) -> String {
        if b.marked.isEmpty { return "Share all \(b.assets.count)" }
        if b.sharing == 0 { return "Keep all \(b.assets.count) on this iPhone" }
        return "Share \(b.sharing), keep \(b.marked.count) back"
    }

    private func go(_ b: UploadBatch) {
        Task { await gate.apply(b); dismiss() }
    }

    private func cell(_ id: String, _ b: UploadBatch) -> some View {
        let off = b.marked.contains(id)
        return LocalThumb(id: id)
            .aspectRatio(1, contentMode: .fill)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(off ? 0.35 : 1)
            .overlay(alignment: .bottomLeading) {
                if off {
                    Label("Kept back", systemImage: "eye.slash.fill").font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 4).background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white).padding(5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if b.flagged[id] != nil {
                    Image(systemName: "text.viewfinder").font(.caption.weight(.bold)).padding(5)
                        .background(Color.sunLit, in: Circle()).foregroundStyle(.black).padding(5)
                }
            }
    }
}

/// Full-screen swipeable & pinch-to-zoom inspector for photos in a review batch.
private struct ReviewZoomView: View {
    let batchID: String
    @ObservedObject private var gate = GateModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var current: String

    init(batchID: String, initialID: String) {
        self.batchID = batchID
        _current = State(initialValue: initialID)
    }

    private var batch: UploadBatch? { gate.state.batches.first { $0.id == batchID } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let b = batch {
                TabView(selection: $current) {
                    ForEach(b.assets, id: \.self) { id in
                        ZoomableLocalPhoto(id: id).tag(id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()

                VStack {
                    HStack {
                        if let idx = b.assets.firstIndex(of: current) {
                            Text("\(idx + 1) of \(b.assets.count)")
                                .font(.callout.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.callout.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    if let why = b.flagged[current] {
                        Label("Flagged: \(why)", systemImage: "text.viewfinder")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.sunLit, in: Capsule())
                            .foregroundStyle(.black)
                    }

                    Spacer()

                    let off = b.marked.contains(current)
                    VStack(spacing: 8) {
                        if let date = assetDate(current) {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        Button {
                            Haptics.tick()
                            gate.toggle(current, in: b.id)
                        } label: {
                            Label(off ? "Kept private on iPhone — tap to share" : "Sharing with family — tap to keep back",
                                  systemImage: off ? "eye.slash.fill" : "checkmark.circle.fill")
                                .font(.callout.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(off ? Color.white.opacity(0.22) : Color.sun, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(16)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
    }

    private func assetDate(_ id: String) -> Date? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject?.creationDate
    }
}

private struct ZoomableLocalPhoto: View {
    let id: String
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in scale = max(1, min(4, lastScale * value.magnification)) }
                                .onEnded { _ in lastScale = scale }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy) {
                                scale = scale > 1.2 ? 1 : 2.5
                                lastScale = scale
                            }
                        }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: id) {
            scale = 1; lastScale = 1
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
            let o = PHImageRequestOptions()
            o.deliveryMode = .highQualityFormat
            o.isNetworkAccessAllowed = true
            o.resizeMode = .fast
            image = await withCheckedContinuation { k in
                PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 1800, height: 1800), contentMode: .aspectFit, options: o) { img, _ in
                    k.resume(returning: img)
                }
            }
        }
    }
}

/// The photos this member kept back on this iPhone, and the one way to take that back: share after all.
struct KeptBackView: View {
    @ObservedObject private var gate = GateModel.shared

    var body: some View {
        List {
            let ids = gate.state.optedOut.keys.sorted()
            if ids.isEmpty { Text("Nothing kept back.").foregroundStyle(.secondary) }
            ForEach(ids, id: \.self) { id in
                HStack(spacing: 12) {
                    LocalThumb(id: id).frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
                    Text((gate.state.optedOut[id] ?? []).isEmpty ? "Not sent: on this iPhone only" : "Not sent, and refused from your other phones")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("Share after all") { Task { await gate.shareAfterAll(id) } }.buttonStyle(.borderless).fontWeight(.semibold)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.paper)
        .navigationTitle("Kept back")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Text("A photo kept back is never sent from this iPhone, and your server refuses it from any phone of yours. Only you can take that back, here.")
                .font(.footnote).foregroundStyle(.secondary).padding(16)
        }
    }
}

/// A photo of this iPhone's Photos library, by identifier, small.
struct LocalThumb: View {
    let id: String
    @State private var image: UIImage?

    var body: some View {
        Rectangle().fill(Color.well)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: id) {
                guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
                let o = PHImageRequestOptions()
                o.deliveryMode = .highQualityFormat
                o.isNetworkAccessAllowed = true
                o.resizeMode = .fast
                image = await withCheckedContinuation { k in
                    PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 240, height: 240), contentMode: .aspectFill, options: o) { img, _ in
                        k.resume(returning: img)
                    }
                }
            }
    }
}
