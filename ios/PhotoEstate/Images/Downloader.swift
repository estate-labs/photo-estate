import BackgroundTasks
import Foundation
import Network
import SwiftUI
import UIKit

/// Out-of-process `URLSessionConfiguration.background` manager for 500-thumbnail PETP packs (`GET /api/thumbs/pack`).
/// When Photo Estate leaves the foreground, all remaining pack offsets (~100-240 tasks) are queued upfront so
/// `nsurlsessiond` downloads them continuously back-to-back with zero background-relaunch backoff stalls, waking
/// the app only to bulk-insert completed packs into `thumbs.db` in single SQLite WAL transactions.
final class ThumbPackBackgroundSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ThumbPackBackgroundSession()
    static let sessionIdentifier = "com.jflam.photoestate.thumbs"
    static let packSize = 500

    private let lock = NSLock()
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "com.jflam.photoestate.thumbs.bg"
        return q
    }()
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.waitsForConnectivity = true
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForResource = 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: delegateQueue)
    }()

    private var bgCompletionHandler: (() -> Void)?
    private var pendingIngests = 0

    private override init() {
        super.init()
        _ = session   // reconnect any in-flight background tasks immediately on launch
    }

    /// Connect the system's background URLSession event completion handler (from AppDelegate).
    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else { completionHandler(); return }
        lock.lock()
        bgCompletionHandler = completionHandler
        lock.unlock()
        _ = session
    }

    /// Queue every remaining pack offset upfront onto `nsurlsessiond` so background downloads run continuously
    /// without waiting for repeated app relaunches.
    func enqueueAll(offsets: [Int], allowCellular: Bool) {
        guard !offsets.isEmpty else { return }
        session.getAllTasks { [weak self] existing in
            guard let self else { return }
            var alreadyQueued: Set<Int> = []
            for t in existing where t.state == .running || t.state == .suspended {
                if let off = Self.offset(of: t) { alreadyQueued.insert(off) }
            }
            for off in offsets where !alreadyQueued.contains(off) {
                var comps = URLComponents(url: Server.baseURL.appendingPathComponent("api/thumbs/pack"), resolvingAgainstBaseURL: false)!
                comps.queryItems = [
                    URLQueryItem(name: "offset", value: String(off)),
                    URLQueryItem(name: "limit", value: String(Self.packSize)),
                ]
                var req = URLRequest(url: comps.url!)
                req.allowsExpensiveNetworkAccess = allowCellular
                req.timeoutInterval = 120
                let task = self.session.downloadTask(with: req)
                task.taskDescription = "pack:\(off)"
                task.priority = URLSessionTask.highPriority
                task.resume()
            }
        }
    }

    /// Cancel any unstarted/in-flight background tasks (e.g. when returning to the fast foreground pool, or on Stop).
    func cancelAll() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    private static func offset(of task: URLSessionTask) -> Int? {
        guard let desc = task.taskDescription, desc.hasPrefix("pack:") else { return nil }
        return Int(desc.dropFirst(5))
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if code == 404 { cancelAll() }
            return
        }

        // Move the downloaded pack file out synchronously before returning (iOS deletes `location` immediately).
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-pack-\(UUID().uuidString).petp")
        guard (try? FileManager.default.moveItem(at: location, to: dest)) != nil else { return }

        lock.lock()
        pendingIngests += 1
        lock.unlock()

        Task.detached(priority: .utility) { [weak self] in
            defer { try? FileManager.default.removeItem(at: dest) }
            var stored = 0
            if let blob = try? Data(contentsOf: dest), let decoded = ThumbPack.decode(blob) {
                stored = await ImageStore.shared.storeThumbs(decoded).stored
            }
            guard let self else { return }
            self.lock.lock()
            self.pendingIngests -= 1
            let done = self.pendingIngests == 0
            self.lock.unlock()

            if stored > 0 {
                await MainActor.run {
                    SyncEngine.shared.markOnline(true)
                    Downloader.shared.notePackProgress(stored: stored)
                }
            }
            if done { self.finishBackgroundEventsIfReady() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Nothing to cancel: other queued offsets continue cleanly in nsurlsessiond.
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        finishBackgroundEventsIfReady()
    }

    private func finishBackgroundEventsIfReady() {
        lock.lock()
        guard pendingIngests == 0, let handler = bgCompletionHandler else { lock.unlock(); return }
        bgCompletionHandler = nil
        lock.unlock()
        DispatchQueue.main.async { handler() }
    }
}

/// Brings photos onto the device ahead of time, so the library is there with no network: a thumbnail
/// of every photo (in fast 500-photo binary packs: multi-connection foreground pool while open, and
/// upfront-queued background URLSession packs when backgrounded or locked so downloads never stall),
/// plus full-screen copies of the ones chosen in Settings.
@MainActor
final class Downloader: ObservableObject {
    static let shared = Downloader()
    static let bgTaskIdentifier = "com.jflam.photoestate.thumbs"

    enum Full: String, CaseIterable, Identifiable {
        case viewed, favourites, year, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .viewed: "Only what I've looked at"
            case .favourites: "Favourites"
            case .year: "Favourites and the last year"
            case .all: "Every photo"
            }
        }
    }

    private static let d = UserDefaults.standard
    @Published var keepThumbs = d.object(forKey: "offline.thumbs") as? Bool ?? true { didSet { Self.d.set(keepThumbs, forKey: "offline.thumbs"); restart() } }
    @Published var full = Full(rawValue: d.string(forKey: "offline.full") ?? "") ?? .favourites { didSet { Self.d.set(full.rawValue, forKey: "offline.full"); restart() } }
    @Published var cellular = d.bool(forKey: "offline.cellular") { didSet { Self.d.set(cellular, forKey: "offline.cellular"); restart() } }
    @Published var capGB = d.object(forKey: "offline.capGB") as? Int ?? 5 { didSet { Self.d.set(capGB, forKey: "offline.capGB"); restart() } }

    @Published private(set) var thumbsHave = 0
    @Published private(set) var thumbsWant = 0
    @Published private(set) var fullHave = 0
    @Published private(set) var fullWant = 0
    @Published private(set) var status = ""
    @Published private(set) var running = false

    private var task: Task<Void, Never>?
    private var remainingPackOffsets: [Int] = []
    private let monitor = NWPathMonitor()
    private var expensive = false
    private var connected = true
    private var bgGraceID: UIBackgroundTaskIdentifier = .invalid

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let changed = self.expensive != path.isExpensive || self.connected != (path.status == .satisfied)
                self.expensive = path.isExpensive
                self.connected = path.status == .satisfied
                if changed && UIApplication.shared.applicationState == .active { self.restart() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    var capBytes: Int64 { Int64(capGB) << 30 }

    func restart() {
        // Returning to foreground: cancel any throttled nsurlsessiond tasks (everything already downloaded is
        // safely committed in thumbs.db) and blast remaining packs at full interactive speed.
        ThumbPackBackgroundSession.shared.cancelAll()
        task?.cancel()
        task = Task { await run() }
    }

    func stop() {
        remainingPackOffsets = []
        ThumbPackBackgroundSession.shared.cancelAll()
        task?.cancel()
    }

    func notePackProgress(stored: Int) {
        thumbsHave = min(thumbsWant, thumbsHave + stored)
    }

    /// Called when the app moves to the background: hand every remaining pack offset upfront to
    /// `URLSessionConfiguration.background` so `nsurlsessiond` downloads continuously with zero
    /// relaunch-backoff pauses, and schedule a `BGProcessingTask` safety net.
    func enteredBackground() {
        let remaining = (thumbsWant - thumbsHave) + (fullWant - fullHave)
        guard remaining > 0 else { return }
        scheduleBackgroundProcessing()
        let offsets = remainingPackOffsets
        if !offsets.isEmpty && connected && (!expensive || cellular) {
            task?.cancel()
            ThumbPackBackgroundSession.shared.enqueueAll(offsets: offsets, allowCellular: cellular)
            return
        }
        if running && bgGraceID == .invalid {
            bgGraceID = UIApplication.shared.beginBackgroundTask(withName: "PhotoEstateDownload") { [weak self] in
                Task { @MainActor in self?.endGraceWindow() }
            }
        }
    }

    func scheduleBackgroundProcessing() {
        let req = BGProcessingTaskRequest(identifier: Self.bgTaskIdentifier)
        req.requiresNetworkConnectivity = true
        req.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(req)
    }

    /// Invoked by iOS/iPadOS `BGTaskScheduler` when the app wakes in the background to catch up on thumbnails.
    func handleBackgroundTask(_ bgTask: BGProcessingTask) {
        scheduleBackgroundProcessing()
        let work = Task {
            let store = ImageStore.shared
            let all = (try? await Catalog.shared.store.read { try $0.query("SELECT sha FROM photos ORDER BY whenk DESC") { $0.text(0) } }) ?? []
            let held = await store.thumbsHeld()
            let todo = keepThumbs ? all.filter { !held.contains($0) } : []
            if todo.count > 1000 && connected && (!expensive || cellular) {
                let offsets = Self.missingOffsets(all: all, held: held)
                ThumbPackBackgroundSession.shared.enqueueAll(offsets: offsets, allowCellular: cellular)
            } else {
                await run()
            }
            bgTask.setTaskCompleted(success: true)
        }
        bgTask.expirationHandler = {
            work.cancel()
            bgTask.setTaskCompleted(success: false)
        }
    }

    private func endGraceWindow() {
        guard bgGraceID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgGraceID)
        bgGraceID = .invalid
    }

    private static func missingOffsets(all: [String], held: Set<String>) -> [Int] {
        let pageSize = ThumbPackBackgroundSession.packSize
        var out: [Int] = []
        var off = 0
        while off < all.count {
            let end = min(off + pageSize, all.count)
            if all[off..<end].contains(where: { !held.contains($0) }) {
                out.append(off)
            }
            off = end
        }
        return out
    }

    /// The photos to keep full-screen copies of, newest first.
    private func wantedFull() async -> [String] {
        let sql: String
        switch full {
        case .viewed: return []
        case .favourites: sql = "fav=1"
        case .year:
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
            sql = "fav=1 OR whenk >= '\(f.string(from: Date().addingTimeInterval(-365 * 86400)))'"
        case .all: sql = "1"
        }
        return (try? await Catalog.shared.store.read { try $0.query("SELECT sha FROM photos WHERE \(sql) ORDER BY whenk DESC") { $0.text(0) } }) ?? []
    }

    private func run() async {
        running = true
        defer {
            running = false
            endGraceWindow()
        }
        let store = ImageStore.shared
        let all = (try? await Catalog.shared.store.read { try $0.query("SELECT sha FROM photos ORDER BY whenk DESC") { $0.text(0) } }) ?? []
        var held = await store.thumbsHeld()
        let known = Set(all)
        if !all.isEmpty { await store.forget(held.subtracting(known).map { $0 }) }     // photos deleted on the server
        let wantFull = await wantedFull()
        await store.trim(to: capBytes, keep: Set(wantFull))
        if Task.isCancelled { return }

        var thumbsTodo = keepThumbs ? all.filter { !held.contains($0) } : []
        let fullTodo = wantFull.filter { !store.has(.preview, $0) }
        thumbsWant = keepThumbs ? all.count : held.intersection(known).count
        thumbsHave = thumbsWant - thumbsTodo.count
        fullWant = wantFull.count
        fullHave = fullWant - fullTodo.count
        guard !thumbsTodo.isEmpty || !fullTodo.isEmpty else {
            remainingPackOffsets = []
            status = all.isEmpty ? "" : "Everything is on this \(Estate.deviceName)."
            return
        }
        guard connected else { status = "No network: will carry on when there is one."; return }
        guard !expensive || cellular else { status = "Waiting for Wi-Fi."; return }

        status = "Downloading…"
        store.retryNetwork()

        var reached = true
        var skipped = 0
        var packSupported = true

        // 1. Large catch-ups (> 1,000 missing thumbs): sweep 500-photo GET packs over the multi-connection
        //    foreground session pool (6 concurrent packs across 3 TCP connections). If the user switches apps
        //    or locks the screen mid-sweep, `enteredBackground()` hands `remainingPackOffsets` straight to
        //    `ThumbPackBackgroundSession` all upfront so nsurlsessiond finishes nonstop.
        if thumbsTodo.count > 1000 {
            let needed = Self.missingOffsets(all: all, held: held)
            remainingPackOffsets = needed
            let fgRes = await fetchThumbPacksGet(needed, lanes: 6)
            if Task.isCancelled { return }
            reached = fgRes.reached
            skipped += fgRes.skipped
            if fgRes.unsupported { packSupported = false }
            remainingPackOffsets = []
            held = await store.thumbsHeld()
            thumbsTodo = keepThumbs ? all.filter { !held.contains($0) } : []
            thumbsHave = thumbsWant - thumbsTodo.count
        }

        // 2. Small catch-ups or stragglers shifted across page boundaries: fast batched POST /api/thumbs/pack
        if reached && packSupported && !thumbsTodo.isEmpty {
            let postRes = await fetchThumbPacksPost(thumbsTodo, batchSize: 250, lanes: 6)
            if postRes.unsupported {
                packSupported = false
            } else {
                reached = postRes.reached
                skipped += postRes.skipped
            }
        }

        // 3. Fallback for older servers without /api/thumbs/pack
        if reached && !packSupported && !thumbsTodo.isEmpty {
            let tRes = await fetch(thumbsTodo, lanes: 12, each: { await store.fetchStatus(.thumb, $0) }, done: { self.thumbsHave += $0 })
            reached = tRes.reached
            skipped += tRes.skipped
        }

        // 4. Full-screen previews chosen in Settings
        if reached && !fullTodo.isEmpty {
            let fRes = await fetch(fullTodo, lanes: 4, each: { await store.fetchStatus(.preview, $0) }, done: { self.fullHave += $0 })
            reached = fRes.reached
            skipped += fRes.skipped
        }
        if Task.isCancelled { return }
        if !reached {
            status = "Can't reach the server: will carry on later."
        } else if skipped > 0 {
            status = "\(skipped.formatted()) \(skipped == 1 ? "item" : "items") unavailable on the server."
        } else {
            status = "Everything is on this \(Estate.deviceName)."
        }
    }

    /// Foreground sweep of 500-photo GET packs across the multi-connection session pool.
    private func fetchThumbPacksGet(_ offsets: [Int], lanes: Int) async -> (reached: Bool, skipped: Int, unsupported: Bool) {
        let store = ImageStore.shared
        let allowCell = cellular
        let pageSize = ThumbPackBackgroundSession.packSize
        var remaining = Set(offsets)
        var next = 0, failures = 0, skipped = 0
        return await withTaskGroup(of: (offset: Int, res: (outcome: ImageStore.FetchOutcome, stored: Int, unavailable: Int)?).self) { group in
            func add() {
                if next < offsets.count {
                    let lane = next
                    let off = offsets[next]; next += 1
                    group.addTask { (off, await store.fetchThumbPackGet(offset: off, limit: pageSize, allowCellular: allowCell, lane: lane)) }
                }
            }
            for _ in 0..<lanes { add() }
            for await (off, res) in group {
                if Task.isCancelled { group.cancelAll(); return (false, skipped, false) }
                guard let res else {
                    group.cancelAll()
                    return (true, skipped, true)
                }
                switch res.outcome {
                case .ok:
                    failures = 0
                    remaining.remove(off)
                    remainingPackOffsets = offsets.filter { remaining.contains($0) }
                    thumbsHave = min(thumbsWant, thumbsHave + res.stored)
                    skipped += res.unavailable
                case .unavailable:
                    failures = 0
                    remaining.remove(off)
                    remainingPackOffsets = offsets.filter { remaining.contains($0) }
                    skipped += res.unavailable
                case .offline:
                    failures += 1
                }
                if failures >= 6 { group.cancelAll(); return (false, skipped, false) }
                if res.outcome == .offline { try? await Task.sleep(for: .milliseconds(400)) }
                add()
            }
            return (true, skipped, false)
        }
    }

    /// Fetch missing thumbnails in batches via POST /api/thumbs/pack (each batch commits in one SQLite transaction).
    private func fetchThumbPacksPost(_ items: [String], batchSize: Int, lanes: Int) async -> (reached: Bool, skipped: Int, unsupported: Bool) {
        var batches: [[String]] = []
        var i = 0
        while i < items.count {
            let end = min(i + batchSize, items.count)
            batches.append(Array(items[i..<end]))
            i = end
        }
        let store = ImageStore.shared
        let allowCell = cellular
        var next = 0, failures = 0, skipped = 0
        return await withTaskGroup(of: (outcome: ImageStore.FetchOutcome, stored: Int, unavailable: Int)?.self) { group in
            func add() {
                if next < batches.count {
                    let b = batches[next]; next += 1
                    group.addTask { await store.fetchThumbPack(shas: b, allowCellular: allowCell) }
                }
            }
            for _ in 0..<lanes { add() }
            for await res in group {
                if Task.isCancelled { group.cancelAll(); return (false, skipped, false) }
                guard let res else {
                    group.cancelAll()
                    return (true, skipped, true)   // 404: server doesn't support /api/thumbs/pack yet
                }
                switch res.outcome {
                case .ok:
                    failures = 0
                    thumbsHave = min(thumbsWant, thumbsHave + res.stored)
                    skipped += res.unavailable
                case .unavailable:
                    failures = 0
                    skipped += res.unavailable
                case .offline:
                    failures += 1
                }
                if failures >= 4 { group.cancelAll(); return (false, skipped, false) }
                if res.outcome == .offline { try? await Task.sleep(for: .milliseconds(400)) }
                add()
            }
            return (true, skipped, false)
        }
    }

    /// Fetch each item, `lanes` at a time. Gives up (reached: false) only after a run of offline/network failures;
    /// items the server answered non-200 for (.unavailable) are skipped without flagging the server unreachable.
    private func fetch(_ items: [String], lanes: Int, each: @escaping (String) async -> ImageStore.FetchOutcome,
                       done: @escaping (Int) -> Void) async -> (reached: Bool, skipped: Int) {
        var next = 0, failures = 0, skipped = 0, pending = 0
        return await withTaskGroup(of: ImageStore.FetchOutcome.self) { group in
            func add() { if next < items.count { let s = items[next]; next += 1; group.addTask { await each(s) } } }
            for _ in 0..<lanes { add() }
            for await outcome in group {
                if Task.isCancelled { group.cancelAll(); return (false, skipped) }
                switch outcome {
                case .ok:
                    failures = 0
                    pending += 1
                case .unavailable:
                    failures = 0
                    skipped += 1
                case .offline:
                    failures += 1
                }
                if pending >= 25 || next >= items.count { done(pending); pending = 0 }
                if failures >= 12 { group.cancelAll(); done(pending); return (false, skipped) }
                if outcome == .offline { try? await Task.sleep(for: .milliseconds(400)) }
                add()
            }
            done(pending)
            return (true, skipped)
        }
    }
}
