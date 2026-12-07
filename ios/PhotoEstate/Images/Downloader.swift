import BackgroundTasks
import Foundation
import Network
import SwiftUI
import UIKit

/// Out-of-process `URLSessionConfiguration.background` manager for 500-thumbnail PETP packs (`GET /api/thumbs/pack`).
/// `nsurlsessiond` keeps downloading ~9 MB packs at full Wi-Fi speed even when Photo Estate is suspended or the
/// iPad/iPhone is locked, waking the app briefly as each pack completes to bulk-insert into `thumbs.db` in one
/// SQLite WAL transaction and enqueue the next offset.
final class ThumbPackBackgroundSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ThumbPackBackgroundSession()
    static let sessionIdentifier = "com.jflam.photoestate.thumbs"
    static let packSize = 500
    private static let windowSize = 4
    private static let offsetsKey = "offline.packOffsets"
    private static let cellularKey = "offline.packCellular"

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

    private var pendingOffsets: [Int] = []
    private var activeOffsets: Set<Int> = []
    private var allowCellular = false
    private var failures = 0
    private var skipped = 0
    private var unsupported = false
    private var bgCompletionHandler: (() -> Void)?
    private var pendingIngests = 0
    private var waiters: [CheckedContinuation<(reached: Bool, skipped: Int, unsupported: Bool), Never>] = []

    private override init() {
        super.init()
        let saved = UserDefaults.standard.array(forKey: Self.offsetsKey) as? [Int] ?? []
        let cell = UserDefaults.standard.bool(forKey: Self.cellularKey)
        pendingOffsets = saved
        allowCellular = cell
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.lock.lock()
            for t in tasks where t.state == .running || t.state == .suspended {
                if let off = Self.offset(of: t) { self.activeOffsets.insert(off) }
            }
            self.lock.unlock()
        }
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !pendingOffsets.isEmpty || !activeOffsets.isEmpty
    }

    /// Connect the system's background URLSession event completion handler (from AppDelegate).
    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else { completionHandler(); return }
        lock.lock()
        bgCompletionHandler = completionHandler
        lock.unlock()
        _ = session
    }

    /// Start or seamlessly continue a background pack sweep over `offsets`, awaiting completion.
    func run(offsets: [Int], allowCellular: Bool) async -> (reached: Bool, skipped: Int, unsupported: Bool) {
        guard !offsets.isEmpty else { return (true, 0, false) }
        return await withCheckedContinuation { cont in
            var shouldRefill = false
            var resetTasks = false
            lock.lock()
            let alreadyRunning = !activeOffsets.isEmpty || !pendingOffsets.isEmpty
            if alreadyRunning && self.allowCellular == allowCellular {
                // Keep healthy in-flight nsurlsessiond tasks running; merge any newly discovered offsets.
                let existing = Set(pendingOffsets).union(activeOffsets)
                let extra = offsets.filter { !existing.contains($0) }
                if !extra.isEmpty {
                    pendingOffsets.append(contentsOf: extra)
                    persistLocked()
                }
                waiters.append(cont)
                shouldRefill = activeOffsets.count < Self.windowSize
            } else {
                resetTasks = alreadyRunning
                pendingOffsets = offsets
                activeOffsets.removeAll()
                self.allowCellular = allowCellular
                failures = 0
                skipped = 0
                unsupported = false
                persistLocked()
                waiters.append(cont)
                shouldRefill = true
            }
            lock.unlock()

            if resetTasks {
                session.getAllTasks { [weak self] tasks in
                    tasks.forEach { $0.cancel() }
                    self?.refill()
                }
            } else if shouldRefill {
                refill()
            }
        }
    }

    /// Cancel all in-flight background pack downloads and clear the persisted queue.
    func cancelAll() {
        lock.lock()
        pendingOffsets.removeAll()
        activeOffsets.removeAll()
        persistLocked()
        let w = waiters
        waiters.removeAll()
        lock.unlock()
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        w.forEach { $0.resume(returning: (false, 0, false)) }
    }

    private func persistLocked() {
        UserDefaults.standard.set(pendingOffsets, forKey: Self.offsetsKey)
        UserDefaults.standard.set(allowCellular, forKey: Self.cellularKey)
    }

    private func refill() {
        var toStart: [(offset: Int, cellular: Bool)] = []
        lock.lock()
        while activeOffsets.count < Self.windowSize && !pendingOffsets.isEmpty && failures < 6 && !unsupported {
            let off = pendingOffsets.removeFirst()
            if activeOffsets.insert(off).inserted {
                toStart.append((off, allowCellular))
            }
        }
        persistLocked()
        let finished = activeOffsets.isEmpty && (pendingOffsets.isEmpty || failures >= 6 || unsupported)
        let res = (reached: failures < 6, skipped: skipped, unsupported: unsupported)
        let w = finished ? waiters : []
        if finished { waiters.removeAll() }
        lock.unlock()

        for item in toStart {
            var comps = URLComponents(url: Server.baseURL.appendingPathComponent("api/thumbs/pack"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [
                URLQueryItem(name: "offset", value: String(item.offset)),
                URLQueryItem(name: "limit", value: String(Self.packSize)),
            ]
            var req = URLRequest(url: comps.url!)
            req.allowsExpensiveNetworkAccess = item.cellular
            req.timeoutInterval = 120
            let task = session.downloadTask(with: req)
            task.taskDescription = "pack:\(item.offset)"
            task.resume()
        }
        if finished {
            w.forEach { $0.resume(returning: res) }
        }
    }

    private static func offset(of task: URLSessionTask) -> Int? {
        guard let desc = task.taskDescription, desc.hasPrefix("pack:") else { return nil }
        return Int(desc.dropFirst(5))
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let off = Self.offset(of: downloadTask)
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0

        if code == 404 {
            lock.lock()
            if let off { activeOffsets.remove(off) }
            pendingOffsets.removeAll()
            unsupported = true
            persistLocked()
            lock.unlock()
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
            refill()
            return
        }

        // Move the downloaded pack file out synchronously before returning (iOS deletes `location` immediately).
        var staged: URL?
        if code == 200 {
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-pack-\(UUID().uuidString).petp")
            if (try? FileManager.default.moveItem(at: location, to: dest)) != nil {
                staged = dest
            }
        }

        guard let fileURL = staged else {
            lock.lock()
            if let off { activeOffsets.remove(off) }
            if code >= 500 || code == 0 { failures += 1 } else { skipped += Self.packSize }
            lock.unlock()
            refill()
            return
        }

        lock.lock()
        pendingIngests += 1
        lock.unlock()

        Task.detached(priority: .utility) { [weak self] in
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blob = try? Data(contentsOf: fileURL)
            let decoded = blob.flatMap(ThumbPack.decode)
            var stored = 0
            var unavail = 0
            if let decoded {
                let res = await ImageStore.shared.storeThumbs(decoded)
                stored = res.stored
                unavail = res.unavailable
            }
            guard let self else { return }
            self.lock.lock()
            if let off { self.activeOffsets.remove(off) }
            if decoded == nil {
                self.failures += 1
            } else {
                self.failures = 0
                self.skipped += unavail
            }
            self.pendingIngests -= 1
            let shouldCompleteBg = self.pendingIngests == 0
            self.lock.unlock()

            if stored > 0 {
                await MainActor.run {
                    SyncEngine.shared.markOnline(true)
                    Downloader.shared.notePackProgress(stored: stored)
                }
            }
            self.refill()
            if shouldCompleteBg { self.finishBackgroundEventsIfReady() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let off = Self.offset(of: task)
        let cancelled = (error as? URLError)?.code == .cancelled
        lock.lock()
        if let off { activeOffsets.remove(off) }
        if !cancelled { failures += 1 }
        lock.unlock()
        if !cancelled {
            Task { @MainActor in SyncEngine.shared.markOnline(false) }
            refill()
        }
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
/// of every photo (in fast 500-photo binary packs over a background URLSession so downloads keep running
/// when the app is in the background or the screen is locked), and full-screen copies of the ones chosen
/// in Settings. Runs on Wi-Fi unless told otherwise, newest photos first, and picks up where it left off.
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
    @Published var keepThumbs = d.object(forKey: "offline.thumbs") as? Bool ?? true { didSet { Self.d.set(keepThumbs, forKey: "offline.thumbs"); restart(force: true) } }
    @Published var full = Full(rawValue: d.string(forKey: "offline.full") ?? "") ?? .favourites { didSet { Self.d.set(full.rawValue, forKey: "offline.full"); restart(force: true) } }
    @Published var cellular = d.bool(forKey: "offline.cellular") { didSet { Self.d.set(cellular, forKey: "offline.cellular"); restart(force: true) } }
    @Published var capGB = d.object(forKey: "offline.capGB") as? Int ?? 5 { didSet { Self.d.set(capGB, forKey: "offline.capGB"); restart(force: true) } }

    @Published private(set) var thumbsHave = 0
    @Published private(set) var thumbsWant = 0
    @Published private(set) var fullHave = 0
    @Published private(set) var fullWant = 0
    @Published private(set) var status = ""
    @Published private(set) var running = false

    private var task: Task<Void, Never>?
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
                if changed { self.restart() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    var capBytes: Int64 { Int64(capGB) << 30 }

    func restart(force: Bool = false) {
        if force {
            ThumbPackBackgroundSession.shared.cancelAll()
            task?.cancel()
            task = Task { await run() }
            return
        }
        // If a run is already actively downloading packs, leave healthy nsurlsessiond transfers intact.
        if running && ThumbPackBackgroundSession.shared.isActive { return }
        task?.cancel()
        task = Task { await run() }
    }

    func stop() {
        ThumbPackBackgroundSession.shared.cancelAll()
        task?.cancel()
    }

    func notePackProgress(stored: Int) {
        thumbsHave = min(thumbsWant, thumbsHave + stored)
    }

    /// Called when the app moves to the background: keep background URLSession packs rolling, request a short
    /// grace window for any active SQLite batch or small POST pack, and schedule a BGProcessingTask safety net.
    func enteredBackground() {
        let remaining = (thumbsWant - thumbsHave) + (fullWant - fullHave)
        guard remaining > 0 else { return }
        scheduleBackgroundProcessing()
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
        scheduleBackgroundProcessing()   // keep periodic catch-up armed if more remains
        let work = Task {
            await run()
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
        guard !thumbsTodo.isEmpty || !fullTodo.isEmpty else { status = all.isEmpty ? "" : "Everything is on this \(Estate.deviceName)."; return }
        guard connected else { status = "No network: will carry on when there is one."; return }
        guard !expensive || cellular else { status = "Waiting for Wi-Fi."; return }

        status = "Downloading…"
        store.retryNetwork()

        var reached = true
        var skipped = 0
        var packSupported = true

        // 1. Large catch-ups (> 1,000 missing thumbs): sweep 500-photo GET packs over URLSessionConfiguration.background
        //    so nsurlsessiond saturates Wi-Fi AND keeps downloading when the user leaves the app or locks the screen.
        if thumbsTodo.count > 1000 {
            let pageSize = ThumbPackBackgroundSession.packSize
            var neededOffsets: [Int] = []
            var off = 0
            while off < all.count {
                let end = min(off + pageSize, all.count)
                if all[off..<end].contains(where: { !held.contains($0) }) {
                    neededOffsets.append(off)
                }
                off = end
            }
            let bgRes = await ThumbPackBackgroundSession.shared.run(offsets: neededOffsets, allowCellular: cellular)
            if Task.isCancelled { return }
            reached = bgRes.reached
            skipped += bgRes.skipped
            if bgRes.unsupported { packSupported = false }
            // Refresh exact held count from thumbs.db after background sweep.
            held = await store.thumbsHeld()
            thumbsTodo = keepThumbs ? all.filter { !held.contains($0) } : []
            thumbsHave = thumbsWant - thumbsTodo.count
        }

        // 2. Small catch-ups or stragglers shifted across page boundaries: fast batched POST /api/thumbs/pack
        if reached && packSupported && !thumbsTodo.isEmpty {
            let postRes = await fetchThumbPacksPost(thumbsTodo, batchSize: 250, lanes: 4)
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
