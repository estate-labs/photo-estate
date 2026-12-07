import Foundation
import UIKit

enum ImageKind: String {
    case thumb      // 360 px: the grid
    case preview    // 1600 px: the viewer
    case large      // 4096 px: zoomed in
}

/// Decoder for PETP v1 binary thumbnail packs (`GET` / `POST /api/thumbs/pack`):
/// 5-byte magic "PETP\x01" + repeated (32-byte raw sha, big-endian UInt32 length, payload bytes).
enum ThumbPack {
    static let magic: [UInt8] = [0x50, 0x45, 0x54, 0x50, 0x01]
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    struct Entry {
        let sha: String
        let data: Data
    }

    static func decode(_ blob: Data) -> [Entry]? {
        guard blob.count >= 5 else { return nil }
        return blob.withUnsafeBytes { raw -> [Entry]? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            for i in 0..<5 where base[i] != magic[i] { return nil }
            var out: [Entry] = []
            out.reserveCapacity(500)
            var pos = 5
            let total = raw.count
            var hexBuf = [UInt8](repeating: 0, count: 64)
            while pos < total {
                guard pos + 36 <= total else { return nil }
                for i in 0..<32 {
                    let b = base[pos + i]
                    hexBuf[i * 2] = hexDigits[Int(b >> 4)]
                    hexBuf[i * 2 + 1] = hexDigits[Int(b & 0x0F)]
                }
                let sha = String(decoding: hexBuf, as: UTF8.self)
                let len = (Int(base[pos + 32]) << 24)
                        | (Int(base[pos + 33]) << 16)
                        | (Int(base[pos + 34]) << 8)
                        | Int(base[pos + 35])
                pos += 36
                guard len >= 0, pos + len <= total else { return nil }
                let payload = len > 0 ? Data(bytes: base + pos, count: len) : Data()
                out.append(Entry(sha: sha, data: payload))
                pos += len
            }
            return out
        }
    }
}

/// Requests for the same image share one download.
private actor Inflight {
    private var tasks: [String: Task<Data?, Never>] = [:]

    func data(_ key: String, _ make: @escaping () async -> Data?) async -> Data? {
        if let t = tasks[key] { return await t.value }
        let t = Task { await make() }
        tasks[key] = t
        let d = await t.value
        tasks[key] = nil
        return d
    }
}

/// The phone's copies of the photos.
///
/// Thumbnails are small and there are a great many, so they live as rows of one SQLite file
/// (`thumbs.db`): one file to open instead of 100,000, and a read is a B-tree lookup. Full-screen
/// images are files, named by the photo's hash, in a folder trimmed to a size cap, least recently
/// viewed first. Both sit in Application Support, so iOS never clears them behind the app's back, and
/// neither is backed up: the server has them all.
final class ImageStore {
    static let shared = ImageStore()

    private let thumbs: Store
    private let memory = NSCache<NSString, UIImage>()
    private let inflight = Inflight()
    private let fullDir = Catalog.folder.appendingPathComponent("full", isDirectory: true)
    private let lock = NSLock()
    private var quietUntil = Date.distantPast     // after a failed request, don't try the network for a moment
    private var wasOnline = false
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 8
        c.urlCache = nil                          // we keep what we fetch ourselves
        c.timeoutIntervalForRequest = 20
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    /// Small pool of independent foreground sessions for bulk pack sweeps so multiple TCP connections
    /// can fill high-bandwidth Wi-Fi across Tailscale's 1280-byte MTU tunnel without single-stream H2 limits.
    private let packSessions: [URLSession] = (0..<3).map { _ in
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 4
        c.urlCache = nil
        c.timeoutIntervalForRequest = 60
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }

    private init() {
        LaunchPerf.mark("imagestore.init.start")
        let path = Catalog.folder.appendingPathComponent("thumbs.db").path
        let schema = "CREATE TABLE IF NOT EXISTS thumbs (sha TEXT PRIMARY KEY, data BLOB NOT NULL);"
        do {
            thumbs = try Store(path: path, schema: schema)
        } catch {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
            thumbs = try! Store(path: path, schema: schema)
        }
        for k in [ImageKind.preview, .large] {
            try? FileManager.default.createDirectory(at: fullDir.appendingPathComponent(k.rawValue), withIntermediateDirectories: true)
        }
        memory.totalCostLimit = 160 << 20
        LaunchPerf.mark("imagestore.init.done")
    }

    // MARK: network

    enum FetchOutcome { case ok, unavailable, offline }

    private var serverUnavailable: Set<String> = []

    private var reachable: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() >= quietUntil
    }

    private func isUnavailable(_ kind: ImageKind, _ sha: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return serverUnavailable.contains("\(kind.rawValue)/\(sha)")
    }

    private func download(_ kind: ImageKind, _ sha: String) async -> Data? {
        guard reachable else { return nil }
        let key = "\(kind.rawValue)/\(sha)"
        let url = Server.baseURL.appendingPathComponent(key)
        do {
            let (data, resp) = try await session.data(from: url)
            if !wasOnline {
                wasOnline = true
                Task { @MainActor in SyncEngine.shared.markOnline(true) }
            }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
                lock.lock(); serverUnavailable.insert(key); lock.unlock()
                return nil
            }
            lock.lock(); serverUnavailable.remove(key); lock.unlock()
            return data
        } catch {
            if (error as? URLError)?.code != .cancelled {
                lock.lock(); quietUntil = Date().addingTimeInterval(8); wasOnline = false; lock.unlock()
                Task { @MainActor in SyncEngine.shared.markOnline(false) }
            }
            return nil
        }
    }

    /// Try the network again now (the app came to the front, or the user asked).
    func retryNetwork() {
        lock.lock()
        quietUntil = .distantPast
        serverUnavailable.removeAll()
        lock.unlock()
    }

    /// Fetch for the background Downloader, distinguishing a server-side 404/500 (.unavailable) from an
    /// unreachable server (.offline) so undecodable items never masquerade as offline.
    func fetchStatus(_ kind: ImageKind, _ sha: String) async -> FetchOutcome {
        let got: Bool
        if kind == .thumb {
            got = await thumbData(sha) != nil
        } else {
            got = await fetch(kind, sha, touch: false) != nil
        }
        if got { return .ok }
        return isUnavailable(kind, sha) ? .unavailable : .offline
    }

    private static func decode(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { UIImage(data: data)?.preparingForDisplay() }.value
    }

    private func remember(_ key: String, _ image: UIImage) {
        memory.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }

    // MARK: thumbnails

    /// A thumbnail that is already decoded, without waiting. The grid asks this first.
    func ready(_ sha: String) -> UIImage? { memory.object(forKey: sha as NSString) }

    /// Batch-read and decode the first screenful of thumbnails from `thumbs.db` in parallel so
    /// the grid paints every visible tile synchronously from `ready(_:)` on frame 1 (zero grey flash).
    func prewarm(_ shas: [String]) async {
        LaunchPerf.mark("prewarm.start (\(shas.count))", onlyOnce: true)
        let missing = shas.filter { LocalPhotos.id($0) == nil && ready($0) == nil }
        guard !missing.isEmpty else { return }
        let marks = Array(repeating: "?", count: missing.count).joined(separator: ",")
        let blobs: [(String, Data)] = (try? await thumbs.read { db in
            try db.query("SELECT sha, data FROM thumbs WHERE sha IN (\(marks))", missing) { ($0.text(0), $0.data(1)) }
                .compactMap { sha, d in d.map { (sha, $0) } }
        }) ?? []
        LaunchPerf.mark("prewarm.sql.done (\(blobs.count) blobs)", onlyOnce: true)
        guard !blobs.isEmpty else { return }
        await withTaskGroup(of: (String, UIImage?).self) { group in
            for (sha, data) in blobs {
                group.addTask(priority: .userInitiated) {
                    (sha, UIImage(data: data)?.preparingForDisplay())
                }
            }
            for await (sha, img) in group {
                if let img { remember(sha, img) }
            }
        }
        LaunchPerf.mark("prewarm.decode.done", onlyOnce: true)
    }

    func thumb(_ sha: String) async -> UIImage? {
        if let i = ready(sha) { return i }
        if LocalPhotos.id(sha) != nil {          // not on the server yet: from Photos
            guard let image = await LocalPhotos.shared.image(sha, px: 360) else { return nil }
            remember(sha, image)
            return image
        }
        var data = await thumbData(sha, network: false)
        if data == nil {            // not on the phone: ask the server, unless the grid has already scrolled past
            try? await Task.sleep(for: .milliseconds(60))
            if Task.isCancelled { return nil }
            data = await thumbData(sha)
        }
        guard let data, let image = await ImageStore.decode(data) else { return nil }
        remember(sha, image)
        return image
    }

    /// The JPEG: from the phone if it is here, else from the server (and then kept).
    func thumbData(_ sha: String, network: Bool = true) async -> Data? {
        if LocalPhotos.id(sha) != nil { return nil }
        if let d = try? await thumbs.read({ try $0.one("SELECT data FROM thumbs WHERE sha=?", [sha]) { $0.data(0) } ?? nil }) { return d }
        guard network else { return nil }
        return await inflight.data(sha) {
            guard let d = await self.download(.thumb, sha) else { return nil }
            _ = try? await self.thumbs.write { try $0.run("INSERT OR REPLACE INTO thumbs VALUES (?, ?)", [sha, d]) }
            return d
        }
    }

    func thumbsHeld() async -> Set<String> {
        Set((try? await thumbs.read { try $0.query("SELECT sha FROM thumbs") { $0.text(0) } }) ?? [])
    }

    /// Bulk-insert a decoded thumbnail pack in one SQLite WAL transaction (hundreds of thumbs in ~15 ms).
    /// Returns how many new/updated thumbs were stored and how many entries were unavailable (empty payload).
    func storeThumbs(_ entries: [ThumbPack.Entry]) async -> (stored: Int, unavailable: Int) {
        var valid: [ThumbPack.Entry] = []
        valid.reserveCapacity(entries.count)
        var unavailable = 0
        for e in entries {
            if e.data.isEmpty { unavailable += 1 } else { valid.append(e) }
        }
        guard !valid.isEmpty else { return (0, unavailable) }
        let stored = (try? await thumbs.write { db -> Int in
            var added = 0
            try db.transaction {
                for e in valid {
                    try db.run("INSERT OR REPLACE INTO thumbs VALUES (?, ?)", [e.sha, e.data])
                    added += 1
                }
            }
            return added
        }) ?? 0
        return (stored, unavailable)
    }

    /// Fetch a 500-thumbnail pack via GET /api/thumbs/pack?offset=N&limit=500 using the interactive foreground
    /// session pool (no nsurlsessiond throttling or extra disk copy) and bulk-insert in one SQLite transaction.
    /// Returns nil on 404 so callers can fall back to single-thumb fetch.
    func fetchThumbPackGet(offset: Int, limit: Int, allowCellular: Bool, lane: Int) async -> (outcome: FetchOutcome, stored: Int, unavailable: Int)? {
        guard reachable else { return (.offline, 0, 0) }
        var comps = URLComponents(url: Server.baseURL.appendingPathComponent("api/thumbs/pack"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        var req = URLRequest(url: comps.url!)
        req.allowsExpensiveNetworkAccess = allowCellular
        req.timeoutInterval = 60
        let s = packSessions[abs(lane) % packSessions.count]
        do {
            let (data, resp) = try await s.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return nil }
            if !wasOnline {
                wasOnline = true
                Task { @MainActor in SyncEngine.shared.markOnline(true) }
            }
            guard code == 200, let entries = ThumbPack.decode(data) else {
                return (.unavailable, 0, limit)
            }
            let (stored, unavailable) = await storeThumbs(entries)
            return (.ok, stored, unavailable)
        } catch {
            if (error as? URLError)?.code != .cancelled {
                lock.lock(); quietUntil = Date().addingTimeInterval(8); wasOnline = false; lock.unlock()
                Task { @MainActor in SyncEngine.shared.markOnline(false) }
            }
            return (.offline, 0, 0)
        }
    }

    /// Fetch a batch of up to 500 thumbnails via POST /api/thumbs/pack and bulk-insert into thumbs.db.
    /// Returns nil when the endpoint isn't supported (404) so callers can fall back cleanly.
    func fetchThumbPack(shas: [String], allowCellular: Bool) async -> (outcome: FetchOutcome, stored: Int, unavailable: Int)? {
        guard reachable, !shas.isEmpty else { return (.offline, 0, 0) }
        var req = URLRequest(url: Server.baseURL.appendingPathComponent("api/thumbs/pack"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.allowsExpensiveNetworkAccess = allowCellular
        req.timeoutInterval = 60
        guard let body = try? JSONSerialization.data(withJSONObject: ["shas": shas]) else { return (.unavailable, 0, 0) }
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return nil }
            if !wasOnline {
                wasOnline = true
                Task { @MainActor in SyncEngine.shared.markOnline(true) }
            }
            guard code == 200, let entries = ThumbPack.decode(data) else {
                return (.unavailable, 0, shas.count)
            }
            let (stored, unavailable) = await storeThumbs(entries)
            return (.ok, stored, unavailable)
        } catch {
            if (error as? URLError)?.code != .cancelled {
                lock.lock(); quietUntil = Date().addingTimeInterval(8); wasOnline = false; lock.unlock()
                Task { @MainActor in SyncEngine.shared.markOnline(false) }
            }
            return (.offline, 0, 0)
        }
    }

    // MARK: full-screen images

    func file(_ kind: ImageKind, _ sha: String) -> URL {
        fullDir.appendingPathComponent(kind.rawValue).appendingPathComponent("\(sha).jpg")
    }

    func has(_ kind: ImageKind, _ sha: String) -> Bool { FileManager.default.fileExists(atPath: file(kind, sha).path) }

    /// The file for a full-screen image: kept from before, else fetched and kept. Nil when it is not on
    /// the phone and the server cannot be reached.
    func fetch(_ kind: ImageKind, _ sha: String, touch: Bool = true) async -> URL? {
        if LocalPhotos.id(sha) != nil { return nil }     // Photos keeps those; nothing to fetch or keep
        let url = file(kind, sha)
        if FileManager.default.fileExists(atPath: url.path) {
            if touch { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
            return url
        }
        let ok = await inflight.data("\(kind.rawValue)/\(sha)") {
            guard let d = await self.download(kind, sha) else { return nil }
            return (try? d.write(to: url, options: .atomic)) == nil ? nil : Data([1])
        }
        return ok == nil ? nil : url
    }

    /// The image to show: the copy kept here, else the iPhone's own Photos if the photo is in it (no
    /// download, and there with no network), else the server.
    func image(_ kind: ImageKind, _ sha: String) async -> UIImage? {
        let px: CGFloat = kind == .large ? 4096 : 1600
        if LocalPhotos.id(sha) != nil { return await LocalPhotos.shared.image(sha, px: px) }
        var soft: UIImage?          // Photos has it, but only a smaller copy on the phone
        if !has(kind, sha), let mine = await OnPhone.image(sha, px: px) {
            if mine.sharp { return mine.image }
            soft = mine.image
        }
        guard let url = await fetch(kind, sha) else { return soft }
        return await Task.detached(priority: .userInitiated) { UIImage(contentsOfFile: url.path)?.preparingForDisplay() }.value
    }

    /// Have the full-screen image ready before it is asked for. A photo in the iPhone's own Photos needs nothing.
    func warm(_ sha: String) async {
        if has(.preview, sha) { return }
        if await OnPhone.asset(sha) != nil { return }
        _ = await fetch(.preview, sha)
    }

    // MARK: housekeeping

    struct Usage {
        var thumbCount = 0
        var thumbBytes: Int64 = 0
        var fullCount = 0
        var fullBytes: Int64 = 0
    }

    private func fullFiles() -> [(url: URL, bytes: Int64, used: Date)] {
        var out: [(URL, Int64, Date)] = []
        for k in [ImageKind.preview, .large] {
            let dir = fullDir.appendingPathComponent(k.rawValue)
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] {
                let v = try? u.resourceValues(forKeys: Set(keys))
                out.append((u, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast))
            }
        }
        return out
    }

    func usage() async -> Usage {
        var u = Usage()
        u.thumbCount = (try? await thumbs.read { try $0.one("SELECT count(*) FROM thumbs") { Int($0.int(0)) } ?? 0 }) ?? 0
        let path = Catalog.folder.appendingPathComponent("thumbs.db").path
        for suffix in ["", "-wal"] {
            u.thumbBytes += ((try? FileManager.default.attributesOfItem(atPath: path + suffix))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let files = await Task.detached { self.fullFiles() }.value
        u.fullCount = files.count
        u.fullBytes = files.reduce(0) { $0 + $1.bytes }
        return u
    }

    /// Delete full-screen images, least recently viewed first, until they fit in `cap` bytes. `keep`
    /// (photos the user asked to have offline) are never deleted.
    func trim(to cap: Int64, keep: Set<String>) async {
        await Task.detached(priority: .utility) {
            var files = self.fullFiles()
            var total = files.reduce(0) { $0 + $1.bytes }
            guard total > cap else { return }
            files.sort { $0.used < $1.used }
            for f in files where total > cap {
                if keep.contains(f.url.deletingPathExtension().lastPathComponent) { continue }
                try? FileManager.default.removeItem(at: f.url)
                total -= f.bytes
            }
        }.value
    }

    /// Remove photos the catalog no longer has.
    func forget(_ shas: [String]) async {
        guard !shas.isEmpty else { return }
        _ = try? await thumbs.write { db in try db.transaction { for s in shas { try db.run("DELETE FROM thumbs WHERE sha=?", [s]) } } }
        for s in shas { for k in [ImageKind.preview, .large] { try? FileManager.default.removeItem(at: file(k, s)) } }
    }

    func clearFull() async {
        for f in fullFiles() { try? FileManager.default.removeItem(at: f.url) }
    }

    func clearThumbs() async {
        memory.removeAllObjects()
        _ = try? await thumbs.write { try $0.exec("DELETE FROM thumbs; VACUUM;") }
    }
}
