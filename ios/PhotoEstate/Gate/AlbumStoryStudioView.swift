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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @StateObject private var studio = StudioRecorder()
    @State private var index = 0
    @State private var guestName = ""
    @State private var editingGuest = false
    @State private var hingePartiallyOpen = false

    private var limitedShas: [String] { Array(shas.prefix(60)) }
    private var useSplit: Bool { sizeClass == .regular || hingePartiallyOpen }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            studioLayout
        }
        .modifier(StudioHingeObserver(partiallyOpen: $hingePartiallyOpen))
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

    @ViewBuilder
    private var studioLayout: some View {
        if useSplit {
            if #available(iOS 27.1, *) {
                ArrangementView {
                    stageWithCounter
                } secondary: {
                    SplitStudioDeck(
                        topBar: topBar,
                        filmstrip: filmstrip,
                        photoGrid: photoGrid,
                        controls: controls,
                        hingePartiallyOpen: hingePartiallyOpen
                    )
                }
                .arrangementViewStyle(.split)
            } else {
                HStack(spacing: 0) {
                    stageWithCounter
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider().overlay(Color.white.opacity(0.12))
                    VStack(spacing: 0) {
                        topBar
                        photoGrid
                        controls
                    }
                    .frame(width: 340)
                    .background(Color(white: 0.06))
                }
            }
        } else {
            VStack(spacing: 0) {
                topBar
                stage
                filmstrip
                controls
            }
        }
    }

    private var stageWithCounter: some View {
        ZStack(alignment: .topLeading) {
            stage
            if studio.state == .recording {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("REC · \(StoryText.clock(studio.seconds))")
                        .font(.caption.weight(.bold).monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(14)
            }
        }
        .background(Color.black)
    }

    private var photoGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 8)], spacing: 8) {
                    ForEach(Array(limitedShas.enumerated()), id: \.offset) { i, sha in
                        Button {
                            Haptics.tick()
                            withAnimation(.snappy(duration: 0.2)) { index = i }
                        } label: {
                            ZStack(alignment: .bottomTrailing) {
                                // The square sets the size: a filled photo is wider or taller than its place.
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay { Thumb(sha: sha) }
                                    .contentShape(Rectangle())
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                Text("\(i + 1)")
                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    .foregroundStyle(i == index ? Color.black : Color.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(i == index ? Color.sun : Color.black.opacity(0.6), in: Capsule())
                                    .padding(4)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(i == index ? Color.sun : Color.clear, lineWidth: 2.5)
                            )
                            .opacity(i == index ? 1 : 0.72)
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .padding(14)
            }
            .onChange(of: index) { _, i in
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(i, anchor: .center) }
            }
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
        .frame(maxWidth: .infinity)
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
    private let clip = AudioClipRecorder()

    func record(startingSha: String) async {
        guard state.can(.asking) else { return }
        clip.stopPreview { playing = $0 }
        clip.dropFile()
        problem = nil
        state = .asking
        let allowed = await AudioClipRecorder.requestPermission()
        guard state == .asking else { return }
        guard allowed else {
            problem = "Microphone access isn’t allowed. Enable it in Settings to record stories."
            state = .refused
            return
        }
        do {
            try await clip.start(prefix: "album-story", interval: 0.2,
                                 onTick: { [weak self] t in self?.seconds = t },
                                 onAutoStop: { [weak self] in self?.stop() })
            guard state == .asking else { clip.cancelRecording(); return }
            seconds = 0
            tracker.start(startingSha)
            chapterCount = tracker.list.count
            state = .recording
        } catch {
            guard state == .asking else { return }
            problem = "Couldn’t start recording right now."
            state = .refused
        }
    }

    func visit(_ sha: String) {
        guard state == .recording else { return }
        let t = clip.currentTime > 0 ? clip.currentTime : seconds
        tracker.visit(sha, at: t)
        chapterCount = tracker.list.count
    }

    func stop() {
        guard state == .recording else { return }
        seconds = clip.stop(previousSeconds: seconds)
        let fin = tracker.finish(totalSec: seconds)
        finalChapters = fin.chapters
        finalPhotos = fin.photos
        state = .recorded
    }

    func togglePreview() { clip.togglePreview { [weak self] in self?.playing = $0 } }

    func cancel() {
        if state == .recording { clip.cancelRecording() }
        clip.stopPreview { playing = $0 }
        state = .idle
    }

    func discard() {
        clip.stopPreview { playing = $0 }
        clip.dropFile()
        finalChapters = []
        finalPhotos = []
        state = .idle
    }

    func teardown() {
        cancel()
        clip.dropFile()
    }

    func save(albumId: Int, guestName: String) async -> Story? {
        guard (state == .recorded || state == .failed), let data = clip.readData() else { return nil }
        clip.stopPreview { playing = $0 }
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
            clip.dropFile()
            state = .sent
            return story
        } catch {
            problem = (error as? APIError)?.description ?? "Your server isn’t reachable."
            state = .failed
            return nil
        }
    }
}

/// Synchronized Narrated Documentary Player: plays an album story's audio and auto-advances through the photos
/// at each chapter timecode, with clickable chapter thumbnails, scrubber, and transcript captions.
struct NarratedAlbumPlayerView: View {
    let story: Story
    var initialSeek: Double = 0

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @StateObject private var player = SyncChapterPlayer()
    @State private var currentIdx = 0
    @State private var hingePartiallyOpen = false

    private var chapters: [StoryChapter] { story.chapters }
    private var useSplit: Bool { sizeClass == .regular || hingePartiallyOpen }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            playerLayout
        }
        .modifier(StudioHingeObserver(partiallyOpen: $hingePartiallyOpen))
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

    @ViewBuilder
    private var playerLayout: some View {
        if useSplit {
            if #available(iOS 27.1, *) {
                ArrangementView {
                    photoStage
                } secondary: {
                    VStack(spacing: 0) {
                        playerHeader
                        Divider().overlay(Color.white.opacity(0.1))
                        chapterStrip
                        if let t = StoryText.transcript(story) {
                            ScrollView {
                                Text(t.text)
                                    .font(.body)
                                    .foregroundStyle(.white.opacity(t.final ? 0.92 : 0.68))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        } else {
                            Spacer(minLength: 0)
                        }
                        scrubberBar
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .background(Color.white.opacity(0.06))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(white: 0.06))
                }
                .arrangementViewStyle(.split)
            } else {
                compactPlayer
            }
        } else {
            compactPlayer
        }
    }

    private var compactPlayer: some View {
        VStack(spacing: 0) {
            playerHeader
            photoStage
            chapterStrip
            VStack(spacing: 10) {
                if let t = StoryText.transcript(story) {
                    Text(t.text)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(t.final ? 0.92 : 0.65))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                }
                scrubberBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Color.white.opacity(0.06))
        }
    }

    private var playerHeader: some View {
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
    }

    private var photoStage: some View {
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
    }

    private var chapterStrip: some View {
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
    }

    private var scrubberBar: some View {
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
        guard let p = await AudioClipRecorder.makePlayer(url: url, at: seek, delegate: self) else { return }
        player = p
        duration = max(p.duration, 1)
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

/// Adapts the secondary studio pane between a multi-column contact sheet (when unfolded, upright or sideways)
/// and a flat tabletop deck with horizontal filmstrip (when half-folded on a kitchen table).
@available(iOS 27.1, *)
private struct SplitStudioDeck<TopBar: View, Filmstrip: View, PhotoGrid: View, Controls: View>: View {
    let topBar: TopBar
    let filmstrip: Filmstrip
    let photoGrid: PhotoGrid
    let controls: Controls
    let hingePartiallyOpen: Bool

    // Only the hinge says the phone is standing on a table. Unfolded and upright, the two panes are above each
    // other as well, and the lower one has room for the photos.
    private var isTabletop: Bool { hingePartiallyOpen }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().overlay(Color.white.opacity(0.1))
            if isTabletop {
                Spacer(minLength: 0)
                filmstrip
                controls
            } else {
                photoGrid
                controls
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.06))
    }
}

private struct StudioHingeObserver: ViewModifier {
    @Binding var partiallyOpen: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, newContext in
                let half = newContext.hinge?.status == .partiallyOpen
                if half != partiallyOpen {
                    withAnimation(.snappy(duration: 0.25)) { partiallyOpen = half }
                }
            }
        } else {
            content
        }
    }
}
