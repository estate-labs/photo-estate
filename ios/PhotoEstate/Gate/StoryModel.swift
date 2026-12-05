import Foundation

/// Questions and stories (multiplayer phase 7, stories.py on the server), as the phone reads and sends them: plain
/// values and functions, with no UIKit, so `ios/Tests/run.sh` checks them on the Mac. The screens are
/// QuestionsView.swift and Teller.swift; the words are the web pages' (app/story-flow.js, app/ask-flow.js).
///
/// A story is sent typed (JSON `{text}`) or spoken: the recording is the whole body of the request, `audio/mp4`
/// (AVAudioRecorder's AAC in an .m4a). An answer goes to `POST /api/questions/<id>/answer`, a story told from the
/// viewer to `POST /api/stories` (typed: `{photos: [sha], text}`; spoken: `?photos=<sha>`).

/// One photo chapter timecode inside a multi-photo / album narration (`story_chapters`).
struct StoryChapter: Equatable, Codable {
    var sha: String
    var startSec: Double
    var endSec: Double?

    enum CodingKeys: String, CodingKey {
        case sha
        case startSec = "start_sec"
        case endSec = "end_sec"
    }

    init(sha: String, startSec: Double, endSec: Double? = nil) {
        self.sha = sha
        self.startSec = startSec
        self.endSec = endSec
    }

    init?(_ j: Any?) {
        guard let d = j as? [String: Any],
              let sha = (d["sha"] as? String) ?? (d["sha256"] as? String),
              let start = (d["start_sec"] as? NSNumber)?.doubleValue else { return nil }
        self.sha = sha
        self.startSec = start
        self.endSec = (d["end_sec"] as? NSNumber)?.doubleValue
    }
}

/// A story as `GET /api/photos/<sha>/stories` or `/api/albums/<id>/stories` lists one.
struct Story: Identifiable, Equatable {
    var id: Int
    var teller: String
    var guestName: String?          // Kitchen Table Mode: who spoke ("Grandma Ruth")
    var albumId: Int?
    var mine: Bool
    var toldAt: Date?
    var text: String?
    var question: String?
    var photos: [String]
    var chapters: [StoryChapter] = []
    var recording: String?          // its address on the server, to play
    var duration: Double?
    var transcript: String?
    var transcriptEditedAt: Date?
    var transcriptState: String?    // nil (typed), waiting, done, failed

    init?(_ j: Any?) {
        guard let d = j as? [String: Any], let id = (d["id"] as? NSNumber)?.intValue else { return nil }
        self.id = id
        teller = (d["told_by"] as? [String: Any])?["name"] as? String ?? "Someone"
        guestName = (d["guest_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        albumId = (d["album_id"] as? NSNumber)?.intValue
        mine = d["mine"] as? Bool ?? false
        toldAt = (d["told_at"] as? String).flatMap(StoryText.date)
        text = d["text"] as? String
        question = (d["question"] as? [String: Any])?["text"] as? String
        photos = d["photos"] as? [String] ?? []
        chapters = (d["chapters"] as? [Any] ?? []).compactMap(StoryChapter.init)
        let rec = d["recording"] as? [String: Any]
        recording = rec?["url"] as? String
        duration = (rec?["seconds"] as? NSNumber)?.doubleValue
        transcript = d["transcript"] as? String
        transcriptEditedAt = (d["transcript_edited_at"] as? String).flatMap(StoryText.date)
        transcriptState = d["transcript_state"] as? String
    }

    var waiting: Bool { recording != nil && transcriptState == "waiting" }
    var canEditTranscript: Bool { mine && recording != nil && transcriptState == "done" }
    var hasChapters: Bool { recording != nil && !chapters.isEmpty }
}

/// A question as `GET /api/questions` lists it, and the inbox item it is dealt in.
struct Question: Identifiable, Equatable {
    var id: Int
    var text: String
    var why: String?
    var photos: [String]            // shas
    var askedAt: Date?
    var asker: String
    var askerIsAgent: Bool
    var forWhom: String?
    var toYou: Bool

    init?(_ j: Any?) {
        guard let d = j as? [String: Any], let id = (d["id"] as? NSNumber)?.intValue else { return nil }
        self.id = id
        text = d["text"] as? String ?? ""
        why = d["why"] as? String
        photos = (d["photos"] as? [[String: Any]] ?? []).compactMap { $0["sha"] as? String }
        askedAt = (d["asked_at"] as? String).flatMap(StoryText.date)
        let by = d["asked_by"] as? [String: Any]
        asker = by?["name"] as? String ?? "Someone"
        askerIsAgent = by?["kind"] as? String == "agent"
        forWhom = d["for"] as? String
        toYou = d["to"] as? String == "you"
    }
}

struct QuestionItem: Equatable {
    var item: Int
    var groupKey: String?
    var questions: [Question]

    init?(_ j: Any?) {
        guard let d = j as? [String: Any], let item = (d["item"] as? NSNumber)?.intValue else { return nil }
        self.item = item
        groupKey = d["group_key"] as? String
        questions = (d["questions"] as? [Any] ?? []).compactMap(Question.init)
    }

    /// The group this item is: its key, or `q<id>` for a question asked on its own (as the inbox item's ref says).
    var group: String { groupKey ?? "q\(questions.map(\.id).min() ?? 0)" }

    static func list(_ j: [String: Any]) -> [QuestionItem] { (j["items"] as? [Any] ?? []).compactMap(QuestionItem.init) }
}

enum StoryText {
    /// Who asks, and whom: "Ada asks you", "The estate’s agent asks the family, for Ben".
    static func askedBy(_ q: Question) -> String {
        let who = q.askerIsAgent ? "The estate’s agent" : q.asker
        let whom = q.toYou ? "you" : "the family"
        return "\(who) asks \(whom)" + (q.askerIsAgent ? ", for \(q.forWhom ?? "the family")" : "")
    }

    /// The title of a question item.
    static func heading(_ item: QuestionItem?) -> String {
        guard let item else { return "Nothing to answer here" }
        let n = item.questions.count
        return n == 1 ? "A question for you" : "\(n) questions" + (item.groupKey.map { " about \($0)" } ?? "")
    }

    /// What a spoken story's words are now: the transcript, or where it is. nil for a typed one.
    static func transcript(_ s: Story) -> (text: String, final: Bool)? {
        guard s.recording != nil else { return nil }
        switch s.transcriptState {
        case "done": return (s.transcript ?? "(nothing could be heard in it)", true)
        case "failed": return ("Not written down yet: it will be tried again.", false)
        default: return ("Being written down…", false)
        }
    }

    /// "Ben" or "Grandma Ruth (recorded by Ben)"
    static func speaker(_ s: Story) -> String {
        if let g = s.guestName, !g.isEmpty { return "\(g) (recorded by \(s.teller))" }
        return s.teller
    }

    /// "Ben · Nov 23, 2026 · spoken" (or "Grandma Ruth (recorded by Ada) · Nov 23, 2026 · spoken")
    static func toldBy(_ s: Story) -> String {
        [speaker(s), s.toldAt.map(day) ?? "", s.recording != nil ? "spoken" : "", s.transcriptEditedAt != nil ? "edited" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Active chapter index at playback time `seconds`, or nil if empty.
    static func chapterAt(_ chapters: [StoryChapter], seconds: Double) -> Int? {
        guard !chapters.isEmpty else { return nil }
        let t = max(0, seconds)
        var idx = 0
        for (i, ch) in chapters.enumerated() {
            if ch.startSec <= t + 0.05 { idx = i } else { break }
        }
        return idx
    }

    /// First chapter matching `sha` (for "Play from 0:38" in the viewer).
    static func chapterFor(_ chapters: [StoryChapter], sha: String) -> StoryChapter? {
        chapters.first { $0.sha == sha }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMM d, yyyy"
        return f
    }()

    private static let isoFormatter = ISO8601DateFormatter()

    static func day(_ d: Date) -> String { dayFormatter.string(from: d) }

    /// A recording's length as a clock: "0:07", "12:34".
    static func clock(_ seconds: Double) -> String {
        let t = max(0, Int(seconds.rounded(.down)))
        return "\(t / 60):" + String(format: "%02d", t % 60)
    }

    static func date(_ s: String) -> Date? { isoFormatter.date(from: s) }

    /// The group an inbox item's ref names (`ask:<group>`), or nil for an item that is no question.
    static func group(ref: String) -> String? { ref.hasPrefix("ask:") ? String(ref.dropFirst(4)) : nil }
}

/// The teller's states, as the web's (app/story-flow.js): a strict table, so a step it does not list is a bug.
enum TellState: String, CaseIterable {
    case idle, asking, refused, recording, recorded, sending, sent, failed

    static let steps: [TellState: Set<TellState>] = [
        .idle: [.asking, .sending],
        .asking: [.recording, .refused, .idle],
        .refused: [.asking, .idle],
        .recording: [.recorded, .failed, .idle],
        .recorded: [.asking, .sending, .idle],
        .sending: [.sent, .failed],
        .sent: [.idle],
        .failed: [.sending, .asking, .idle],
    ]

    func can(_ to: TellState) -> Bool { Self.steps[self]?.contains(to) ?? false }
}

/// What is sent, and where.
enum StorySend {
    case text(String)
    case recording(Data)

    static let audioType = "audio/mp4"           // AVAudioRecorder's AAC .m4a: a type the server takes (stories.AUDIO)
    static let longest: TimeInterval = 15 * 60   // a recording stops by itself then (well inside the server's 8 MiB)

    /// The request that answers question `qid` (or, with `qid` nil, tells a story about `photo`).
    func request(base: URL, question qid: Int?, photo: String?) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(qid.map { "api/questions/\($0)/answer" } ?? "api/stories"),
                              resolvingAgainstBaseURL: false)!
        if qid == nil, case .recording = self, let photo { c.queryItems = [URLQueryItem(name: "photos", value: photo)] }
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        switch self {
        case .text(let t):
            var body: [String: Any] = ["text": t]
            if qid == nil, let photo { body["photos"] = [photo] }
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        case .recording(let d):
            r.setValue(Self.audioType, forHTTPHeaderField: "Content-Type")
            r.httpBody = d
        }
        return r
    }

    /// `POST /api/stories/<id>/transcript` with `{"transcript": ...}` to save the teller's correction.
    static func editTranscriptRequest(base: URL, story id: Int, transcript: String) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent("api/stories/\(id)/transcript"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["transcript": transcript])
        return r
    }

    /// `POST /api/stories` for a spoken album narration with `X-Story-Chapters`, `album_id`, and optional `guest_name`.
    static func albumRecordingRequest(base: URL, data: Data, seconds: Double, albumId: Int?, guestName: String?,
                                      chapters: [StoryChapter], photos: [String]) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent("api/stories"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "seconds", value: String(format: "%.1f", max(0, seconds)))]
        if let albumId { items.append(URLQueryItem(name: "album_id", value: String(albumId))) }
        if let g = guestName?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            items.append(URLQueryItem(name: "guest_name", value: g))
        }
        if !photos.isEmpty { items.append(URLQueryItem(name: "photos", value: photos.joined(separator: ","))) }
        c.queryItems = items
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue(Self.audioType, forHTTPHeaderField: "Content-Type")
        if !chapters.isEmpty, let json = try? JSONEncoder().encode(chapters), let str = String(data: json, encoding: .utf8) {
            r.setValue(str, forHTTPHeaderField: "X-Story-Chapters")
        }
        r.httpBody = data
        return r
    }

    /// `POST /api/questions` for human-initiated "Ask for stories".
    static func askRequest(base: URL, photos: [String], text: String, to: Int?, groupKey: String?) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent("api/questions"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["photos": photos, "text": text]
        if let to { body["to"] = to }
        if let g = groupKey, !g.isEmpty { body["group_key"] = g }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return r
    }
}

/// Pure chapter timestamp tracker for Album Story Studio (mirrors `app/story-studio-flow.js`).
struct ChapterRecorder {
    private(set) var list: [StoryChapter] = []

    private static func round1(_ n: Double) -> Double { (max(0, n) * 10).rounded() / 10 }

    mutating func start(_ sha: String) {
        list = sha.isEmpty ? [] : [StoryChapter(sha: sha, startSec: 0, endSec: nil)]
    }

    mutating func visit(_ sha: String, at elapsedSec: Double) {
        guard !sha.isEmpty else { return }
        let t = Self.round1(elapsedSec)
        guard let cur = list.last else { list.append(StoryChapter(sha: sha, startSec: t, endSec: nil)); return }
        if cur.sha == sha { return }
        let clamped = max(cur.startSec, t)
        list[list.count - 1].endSec = clamped
        list.append(StoryChapter(sha: sha, startSec: clamped, endSec: nil))
    }

    func finish(totalSec: Double) -> (chapters: [StoryChapter], photos: [String]) {
        guard !list.isEmpty else { return ([], []) }
        let end = Self.round1(totalSec)
        var raw = list
        raw[raw.count - 1].endSec = max(raw[raw.count - 1].startSec, end)
        var kept: [StoryChapter] = []
        for c in raw {
            let dur = (c.endSec ?? c.startSec) - c.startSec
            if dur < 0.25 && raw.count > 1 { continue }
            if let last = kept.last, last.sha == c.sha {
                kept[kept.count - 1].endSec = c.endSec
            } else {
                if !kept.isEmpty { kept[kept.count - 1].endSec = c.startSec }
                kept.append(c)
            }
        }
        var out = kept.isEmpty ? [raw[0]] : kept
        out[0].startSec = 0
        out[out.count - 1].endSec = max(out[out.count - 1].startSec, end)
        var seen = Set<String>()
        let photos = out.map(\.sha).filter { seen.insert($0).inserted }
        return (out, photos)
    }
}
