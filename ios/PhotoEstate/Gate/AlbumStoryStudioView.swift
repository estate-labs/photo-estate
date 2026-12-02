import AVFoundation
import SwiftUI

/// Native Album Story Studio ("Hit Record once & flip through the shoebox") + Pass-the-iPad Kitchen Table Mode.
/// One continuous AAC `.m4a` recording across the album; swiping or tapping Prev/Next silently stamps
/// `{ sha, start_sec, end_sec }` chapter timecodes via `ChapterRecorder`.
struct AlbumStoryStudioView: View {
    let album: Album
    let shas: [String]
    var onSaved: (Story) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var studio = StudioRecorder()
    @State private var index = 0
    @State private var guestName = ""
    @State private var editingGuest = false

    private var limitedShas: [String] { Array(shas.prefix(60)) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                stage
                filmstrip
                controls
            }
        }
        .tint(.sun)
        .onDisappear { studio.teardown() }
        .alert("Recording as (Kitchen Table Mode)", isPresented: $editingGuest) {
            TextField("e.g. Grandma Ruth (leave blank for yourself)", text: $guestName)
            Button("Done") {}
            Button("Clear", role: .destructive) { guestName = "" }
        } message: {
            Text("Hand your iPhone or iPad to a family member. Their name is saved alongside yours.")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.title(18, .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("Photo \(min(index + 1, max(limitedShas.count, 1))) of \(limitedShas.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            Button {
                editingGuest = true
            } label: {
                Label(guestName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Recording as: You" : guestName,
                      systemImage: "person.wave.2")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(guestName.isEmpty ? Color.white.opacity(0.14) : Color.sun.opacity(0.28), in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(studio.state == .sending)

            Button {
                studio.cancel()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.callout.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(9)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Studio")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var stage: some View {
        TabView(selection: $index) {
            ForEach(Array(limitedShas.enumerated()), id: \.offset) { i, sha in
                StudioPhoto(sha: sha).tag(i)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: index) { _, newIdx in
            guard limitedShas.indices.contains(newIdx) else { return }
            studio.visit(limitedShas[newIdx])
        }
    }

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(limitedShas.enumerated()), id: \.offset) { i, sha in
                        Button {
                            Haptics.tick()
                            withAnimation(.snappy(duration: 0.2)) { index = i }
                        } label: {
                            Thumb(sha: sha)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(i == index ? Color.sun : Color.clear, lineWidth: 2)
                                )
                                .opacity(i == index ? 1 : 0.6)
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onChange(of: index) { _, i in
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(i, anchor: .center) }
            }
        }
        .background(Color.white.opacity(0.05))
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if let problem = studio.problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            switch studio.state {
            case .idle, .refused:
                HStack(spacing: 14) {
                    navButton(icon: "chevron.left", disabled: index <= 0) { index = max(0, index - 1) }
                    Button {
                        Haptics.tap()
                        guard limitedShas.indices.contains(index) else { return }
                        Task { await studio.record(startingSha: limitedShas[index]) }
                    } label: {
                        Label("Record Story", systemImage: "mic.fill")
                            .font(.headline)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 13)
                            .background(Color.sun, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                    navButton(icon: "chevron.right", disabled: index >= limitedShas.count - 1) {
                        index = min(limitedShas.count - 1, index + 1)
                    }
                }
                Text("Hit Record once and swipe through the photos as you talk — each photo is chaptered automatically.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)

            case .asking:
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Starting microphone…").foregroundStyle(.white)
                    Button("Cancel") { studio.cancel() }.buttonStyle(.bordered)
                }

            case .recording:
                HStack(spacing: 14) {
                    navButton(icon: "chevron.left", disabled: index <= 0) { index = max(0, index - 1) }
                    Button {
                        Haptics.tap()
                        studio.stop()
                    } label: {
                        HStack(spacing: 8) {
                            Circle().fill(.white).frame(width: 9, height: 9)
                            Text("Stop · \(StoryText.clock(studio.seconds))")
                                .font(.headline.monospacedDigit())
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 13)
                        .background(Color.red, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    navButton(icon: "chevron.right", disabled: index >= limitedShas.count - 1) {
                        index = min(limitedShas.count - 1, index + 1)
                    }
                }
                Text("\(studio.chapterCount) \(studio.chapterCount == 1 ? "chapter" : "chapters") stamped · swipe or tap arrows to advance")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))

            case .recorded, .sending, .failed:
                HStack(spacing: 12) {
                    Button {
                        studio.togglePreview()
                    } label: {
                        Label(studio.playing ? "Pause" : "Listen", systemImage: studio.playing ? "pause.fill" : "play.fill")
                            .font(.callout.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .disabled(studio.state == .sending)

                    Text("\(studio.finalChapters.count) \(studio.finalChapters.count == 1 ? "chapter" : "chapters") · \(StoryText.clock(studio.seconds))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.78))

                    Spacer()

                    if studio.state != .sending {
                        Button("Discard") { studio.discard() }
                            .buttonStyle(.bordered)
                    }
                    Button {
                        Task {
                            if let saved = await studio.save(albumId: album.id, guestName: guestName) {
                                Haptics.tap()
                                onSaved(saved)
                                dismiss()
                            }
                        }
                    } label: {
                        Text(studio.state == .sending ? "Saving…" : studio.state == .failed ? "Try again" : "Save story")
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(studio.state == .sending)
                }

            case .sent:
                Label("Saved to this album", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.sun)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color.white.opacity(0.06))
    }

    private func navButton(icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tick()
            withAnimation(.snappy(duration: 0.2)) { action() }
        } label: {
            Image(systemName: icon)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.white.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.3 : 1)
    }
}

@MainActor
private final class StudioRecorder: ObservableObject {
    @Published private(set) var state: TellState = .idle
    @Published private(set) var seconds: Double = 0
    @Published private(set) var chapterCount = 0
    @Published private(set) var finalChapters: [StoryChapter] = []
    @Published private(set) var finalPhotos: [String] = []
    @Published private(set) var playing = false
    @Published private(set) var problem: String?

    private var tracker = ChapterRecorder()
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var file: URL?
    private var timer: Timer?

    func record(startingSha: String) async {
        guard state.can(.asking) else { return }
        stopPreview()
        dropFile()
        problem = nil
        state = .asking
        let allowed: Bool
        switch AVAudioApplication.shared.recordPermission {
        case .granted: allowed = true
        case .denied: allowed = false
        default: allowed = await AVAudioApplication.requestRecordPermission()
        }
        guard state == .asking else { return }
        guard allowed else {
            problem = "Microphone access isn’t allowed. Enable it in Settings to record stories."
            state = .refused
            return
        }
        do {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("album-story-\(UUID().uuidString).m4a")
            let r = try await Task.detached(priority: .userInitiated) { () throws -> AVAudioRecorder in
                let s = AVAudioSession.sharedInstance()
                try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try s.setActive(true)
                let r = try AVAudioRecorder(url: f, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ])
                guard r.record(forDuration: StorySend.longest) else { throw CocoaError(.featureUnsupported) }
                return r
            }.value
            guard state == .asking else { r.stop(); r.deleteRecording(); return }
            recorder = r
            file = f
            seconds = 0
            tracker.start(startingSha)
            chapterCount = tracker.list.count
            state = .recording
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            guard state == .asking else { return }
            problem = "Couldn’t start recording right now."
            state = .refused
        }
    }

    func visit(_ sha: String) {
        guard state == .recording else { return }
        let t = recorder?.currentTime ?? seconds
        tracker.visit(sha, at: t)
        chapterCount = tracker.list.count
    }

    private func tick() {
        guard state == .recording, let r = recorder else { return }
        if r.isRecording { seconds = r.currentTime } else { stop() }
    }

    func stop() {
        guard state == .recording, let r = recorder else { return }
        seconds = max(seconds, r.currentTime)
        r.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        let fin = tracker.finish(totalSec: seconds)
        finalChapters = fin.chapters
        finalPhotos = fin.photos
        state = .recorded
    }

    func togglePreview() {
        guard let f = file else { return }
        if playing { stopPreview(); return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        player = try? AVAudioPlayer(contentsOf: f)
        playing = player?.play() ?? false
        Task { [weak self] in
            while let p = self?.player, p.isPlaying { try? await Task.sleep(for: .milliseconds(200)) }
            self?.playing = false
        }
    }

    func cancel() {
        if state == .recording {
            recorder?.stop(); recorder?.deleteRecording(); recorder = nil
            timer?.invalidate(); timer = nil
            file = nil
        }
        stopPreview()
        state = .idle
    }

    func discard() {
        stopPreview()
        dropFile()
        finalChapters = []
        finalPhotos = []
        state = .idle
    }

    func teardown() {
        cancel()
        dropFile()
    }

    func save(albumId: Int, guestName: String) async -> Story? {
        guard (state == .recorded || state == .failed), let f = file, let data = try? Data(contentsOf: f) else { return nil }
        stopPreview()
        problem = nil
        state = .sending
        do {
            let req = StorySend.albumRecordingRequest(
                base: Server.baseURL,
                data: data,
                seconds: seconds,
                albumId: albumId,
                guestName: guestName,
                chapters: finalChapters,
                photos: finalPhotos
            )
            guard let story = Story(try await API.json(req)) else {
                problem = "The server’s answer could not be read."
                state = .failed
                return nil
            }
            dropFile()
            state = .sent
            return story
        } catch {
            problem = (error as? APIError)?.description ?? "Your server isn’t reachable."
            state = .failed
            return nil
        }
    }

    private func stopPreview() { player?.stop(); player = nil; playing = false }
    private func dropFile() {
        if let f = file { try? FileManager.default.removeItem(at: f) }
        file = nil
    }
}

/// Synchronized Narrated Documentary Player: plays an album story's audio and auto-advances through the photos
/// at each chapter timecode, with clickable chapter thumbnails, scrubber, and transcript captions.
struct NarratedAlbumPlayerView: View {
    let story: Story
    var initialSeek: Double = 0

    @Environment(\.dismiss) private var dismiss
    @StateObject private var player = SyncChapterPlayer()
    @State private var currentIdx = 0

    private var chapters: [StoryChapter] { story.chapters }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(StoryText.speaker(story))
                            .font(.title(18, .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if chapters.indices.contains(currentIdx) {
                            Text("Chapter \(currentIdx + 1) of \(chapters.count) · \(StoryText.clock(chapters[currentIdx].startSec))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    Spacer()
                    Button {
                        player.stop()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.callout.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(9)
                            .background(Color.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                ZStack {
                    if chapters.indices.contains(currentIdx) {
                        StudioPhoto(sha: chapters[currentIdx].sha)
                            .id(chapters[currentIdx].sha)
                            .transition(.opacity)
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.easeInOut(duration: 0.35), value: currentIdx)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(chapters.enumerated()), id: \.offset) { i, ch in
                                Button {
                                    Haptics.tick()
                                    player.seek(to: ch.startSec)
                                    currentIdx = i
                                } label: {
                                    ZStack(alignment: .bottom) {
                                        Thumb(sha: ch.sha)
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        Text(StoryText.clock(ch.startSec))
                                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4)
                                            .background(.black.opacity(0.68), in: Capsule())
                                            .padding(.bottom, 3)
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(i == currentIdx ? Color.sun : Color.clear, lineWidth: 2)
                                    )
                                    .opacity(i == currentIdx ? 1 : 0.62)
                                }
                                .buttonStyle(.plain)
                                .id(i)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: currentIdx) { _, i in
                        withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(i, anchor: .center) }
                    }
                }
                .background(Color.white.opacity(0.05))

                VStack(spacing: 10) {
                    if let t = StoryText.transcript(story) {
                        Text(t.text)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(t.final ? 0.92 : 0.65))
                            .lineLimit(3)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        Button {
                            player.toggle()
                        } label: {
                            Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(Color.sun)
                        }
                        .buttonStyle(.plain)
                        .disabled(player.loading)

                        Text(StoryText.clock(player.currentTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))

                        Slider(value: Binding(
                            get: { player.currentTime },
                            set: { player.seek(to: $0) }
                        ), in: 0...max(player.duration, 1))
                        .tint(.sun)

                        Text(StoryText.clock(player.duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(Color.white.opacity(0.06))
            }
        }
        .task {
            if let idx = StoryText.chapterAt(chapters, seconds: initialSeek) { currentIdx = idx }
            if let url = story.recording {
                await player.load(url: url, seek: initialSeek)
            }
        }
        .onChange(of: player.currentTime) { _, t in
            if let idx = StoryText.chapterAt(chapters, seconds: t), idx != currentIdx {
                currentIdx = idx
            }
        }
        .onDisappear { player.stop() }
    }
}

@MainActor
private final class SyncChapterPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing = false
    @Published private(set) var loading = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 1

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(url: String, seek: Double) async {
        loading = true
        defer { loading = false }
        guard let data = try? await API.data(url) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard let p = try? AVAudioPlayer(data: data) else { return }
        p.delegate = self
        player = p
        duration = max(p.duration, 1)
        if seek > 0 { p.currentTime = min(seek, p.duration) }
        currentTime = p.currentTime
        if p.play() {
            playing = true
            startTimer()
        }
    }

    func toggle() {
        guard let p = player else { return }
        if p.isPlaying {
            p.pause(); playing = false; stopTimer()
        } else {
            if p.play() { playing = true; startTimer() }
        }
    }

    func seek(to sec: Double) {
        guard let p = player else { return }
        p.currentTime = max(0, min(sec, p.duration))
        currentTime = p.currentTime
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        playing = false
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
            }
        }
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playing = false
            self.stopTimer()
            self.currentTime = self.duration
        }
    }
}

/// Sheet listing all stories told about an album, with 1-tap synchronized playback for chaptered stories.
struct AlbumStoriesSheet: View {
    let album: Album
    let stories: [Story]
    var onPlay: (Story) -> Void
    var onNarrate: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if stories.isEmpty {
                    ContentUnavailableView("No stories yet", systemImage: "waveform",
                                           description: Text("Narrate this album to capture the memories behind these photos."))
                } else {
                    ForEach(stories) { s in
                        VStack(alignment: .leading, spacing: 8) {
                            StoryRow(story: s, showQuestion: true)
                            if s.hasChapters {
                                Button {
                                    dismiss()
                                    onPlay(s)
                                } label: {
                                    Label("Listen with photos (\(s.chapters.count) chapters)", systemImage: "play.rectangle.fill")
                                        .font(.callout.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .background(Color.paper)
            .navigationTitle("Stories · \(album.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss(); onNarrate() } label: { Label("Narrate", systemImage: "mic.fill") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .tint(.sun)
    }
}

/// Human-initiated "Ask for stories" (`POST /api/questions`) from any album.
struct AskForStoriesSheet: View {
    let album: Album
    let shas: [String]
    var onAsked: (String) -> Void

    @ObservedObject private var gate = GateModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var toMember: Int? = nil       // nil = the whole family
    @State private var question = ""
    @State private var sending = false
    @State private var problem: String?

    private var others: [GateModel.MemberSummary] {
        gate.members.filter { $0.id != gate.me?.id }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Ask whom", selection: $toMember) {
                        Text("The whole family").tag(Int?.none)
                        ForEach(others) { m in
                            Text(m.name).tag(Int?.some(m.id))
                        }
                    }
                } footer: {
                    Text("About “\(album.title)” (\(min(shas.count, 20)) \(min(shas.count, 20) == 1 ? "photo" : "photos")).")
                }

                Section("Your question") {
                    TextField("Who is in this photo, or what do you remember from that day?", text: $question, axis: .vertical)
                        .lineLimit(3...8)
                }

                if let problem {
                    Section { Text(problem).foregroundStyle(.red).font(.footnote) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.paper)
            .navigationTitle("Ask for stories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(sending ? "Sending…" : "Send") { Task { await submit() } }
                        .fontWeight(.semibold)
                        .disabled(sending || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(.sun)
    }

    private func submit() async {
        let cleaned = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !shas.isEmpty else { return }
        sending = true
        problem = nil
        defer { sending = false }
        do {
            let req = StorySend.askRequest(base: Server.baseURL, photos: Array(shas.prefix(20)),
                                           text: cleaned, to: toMember, groupKey: album.title)
            let j = try await API.json(req)
            let to = j["to"] as? String ?? "the family"
            Haptics.tap()
            onAsked("Asked \(to)")
            dismiss()
        } catch {
            problem = (error as? APIError)?.description ?? "Your server isn’t reachable."
        }
    }
}

private struct StudioPhoto: View {
    let sha: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(12)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: sha) {
            image = await ImageStore.shared.image(.preview, sha)
        }
    }
}
