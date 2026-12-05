import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Sends photos from inside the app. It is the way to send photos that were taken before the system
/// uploader was switched on, the fallback if the system uploader does not run, and how the photos a
/// member approved in the Inbox are sent at once (the phone gate: PhoneGate.swift).
///
/// Each resource is exported to a temporary file (fetching it from iCloud if it was optimised away),
/// hashed, uploaded in one POST with its hash (`X-Content-SHA256`), and forgotten. The server ignores files
/// it already has, so running this twice, or alongside the system uploader, only costs the bandwidth. A photo
/// this phone holds back by its identifier (kept back, or in a batch to look over: `Gate.held`) is not read. A
/// file whose hash this member opted out of is not sent: the phone knows (`Gate.refused`), or the server
/// says so before the body (`X-Upload-Refused`), and the photo is kept back on this iPhone from then on.
@MainActor
final class ForegroundUploader: ObservableObject {
    static let shared = ForegroundUploader()

    @Published var running = false
    @Published var status = "Nothing sent yet."
    @Published var sent = 0
    @Published var skipped = 0
    @Published var kept = 0             // opted out: not sent
    @Published var failed = 0
    @Published var total = 0

    private var task: Task<Void, Never>?

    /// The last `days` days of photos ("Upload recent photos", the `everything` policy's backlog).
    func start(days: Int) {
        guard !running else { return }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "creationDate > %@", Date().addingTimeInterval(-Double(days) * 86400) as NSDate)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        begin(PHAsset.fetchAssets(with: opts), empty: "No photos in the last \(days) days.")
    }

    /// These photos, approved in the Inbox (by identifier: PhotoKit leaves out what is in the Hidden album).
    func send(_ ids: [String]) {
        guard !running, !ids.isEmpty else { return }
        begin(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil), empty: "Nothing to send.")
    }

    /// Photos chosen directly from the system `PhotosPicker` — works with zero Photo Library permission.
    func sendPicked(_ items: [PhotosPickerItem]) {
        guard !running, !items.isEmpty else { return }
        running = true
        sent = 0; skipped = 0; kept = 0; failed = 0; total = items.count
        status = "Sending \(items.count) picked photo\(items.count == 1 ? "" : "s")…"
        task = Task {
            await runPicked(items)
            running = false
            GateModel.shared.reload()
            if sent > 0 {
                await SyncEngine.shared.sync()
                await GateModel.shared.refresh()
            }
        }
    }

    func stop() { task?.cancel() }

    private func begin(_ assets: PHFetchResult<PHAsset>, empty: String) {
        running = true
        sent = 0; skipped = 0; kept = 0; failed = 0
        task = Task { await run(assets, empty: empty); running = false; GateModel.shared.reload() }
    }

    private func run(_ assets: PHFetchResult<PHAsset>, empty: String) async {
        total = assets.count
        status = total == 0 ? empty : "Sending \(total) photos and videos…"
        var files = 0
        assets.enumerateObjects { a, _, _ in files += PHAssetResource.assetResources(for: a).filter(UploadRequest.wanted).count }
        let batch = (id: UploadRequest.newBatch(), count: files)   // the server catalogues them when the last is in
        var i = 0
        while i < assets.count, !Task.isCancelled {
            let asset = assets.object(at: i)
            let st = GateStore.read()
            if Gate.held(asset.localIdentifier, st) || (st.policy == .manual && !st.approved.contains(asset.localIdentifier)) {
                kept += 1; i += 1; continue
            }   // kept back, to look over, or switched to manual mid-flight
            var done = true, back = false
            for r in PHAssetResource.assetResources(for: asset) where UploadRequest.wanted(r) {
                switch await upload(asset, r, batch) {
                case .sent: sent += 1
                case .exists: skipped += 1
                case .kept(let sha):
                    back = true
                    GateStore.update { Gate.keptBack(asset.localIdentifier, sha: sha, &$0) }
                case .failed(let why): failed += 1; done = false; status = why
                }
            }
            if back { kept += 1 } else if done { GateStore.update { Gate.sent(asset.localIdentifier, &$0) } }
            i += 1
            if failed == 0 { status = "Sent \(sent), already there \(skipped)" + (kept > 0 ? ", kept back \(kept)" : "") + ", of \(total)." }
        }
        if Task.isCancelled { status = "Stopped. Sent \(sent), already there \(skipped)." }
    }

    private enum Outcome { case sent, exists, kept(String), failed(String) }

    private func upload(_ asset: PHAsset, _ r: PHAssetResource, _ batch: (id: String, count: Int)) async -> Outcome {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let name = UploadRequest.name(r) ?? "?"
        do {
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = true
            try await PHAssetResourceManager.default().writeData(for: r, toFile: file, options: o)
            let sha = try FileHash.sha256(file)
            if Gate.refused(sha, GateStore.read()) { return .kept(sha) }     // opted out, by this member: not sent
            let req = UploadRequest.make(asset: asset, resource: r, batch: batch, sha256: sha)
            let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: file)
            switch UploadRequest.answer(resp as? HTTPURLResponse) {
            case .stored: return .sent
            case .exists: return .exists
            case .refused(let why): return why == "opted_out" ? .kept(sha) : .exists   // purged: the estate will never take it
            case .failed(let code): return .failed("\(name): server said \(code) \(String(decoding: data.prefix(120), as: UTF8.self))")
            }
        } catch {
            return .failed("\(name): \(error.localizedDescription)")
        }
    }

    private struct PickedFile: Transferable {
        let url: URL
        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .item) { received in
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("pick-\(UUID().uuidString.prefix(8))", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dst = dir.appendingPathComponent(received.file.lastPathComponent)
                try FileManager.default.copyItem(at: received.file, to: dst)
                return Self(url: dst)
            }
        }
    }

    private func runPicked(_ items: [PhotosPickerItem]) async {
        let batch = (id: UploadRequest.newBatch(), count: items.count)
        let hasAuth = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        for item in items {
            if Task.isCancelled { break }
            switch await uploadPicked(item, batch: batch, hasAuth: hasAuth) {
            case .sent: sent += 1
            case .exists: skipped += 1
            case .kept(let sha):
                kept += 1
                if let id = item.itemIdentifier {
                    GateStore.update { Gate.keptBack(id, sha: sha, &$0) }
                }
            case .failed(let why): failed += 1; status = why
            }
            if failed == 0 {
                status = "Sent \(sent), already there \(skipped)" + (kept > 0 ? ", kept back \(kept)" : "") + ", of \(total)."
            }
        }
        if Task.isCancelled { status = "Stopped. Sent \(sent), already there \(skipped)." }
    }

    private func uploadPicked(_ item: PhotosPickerItem, batch: (id: String, count: Int), hasAuth: Bool) async -> Outcome {
        // If full library access is already granted and we have a localIdentifier, reuse the exact PhotoKit
        // upload path so Live Photos and asset metadata match 1-for-1 without duplicating files.
        if hasAuth, let id = item.itemIdentifier,
           let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
            GateStore.update { Gate.pick([id], &$0) }
            // Obey PhoneGate.tla: lift any tombstone on the server before uploading an explicitly picked photo.
            if !GateStore.read().unsentLift.isEmpty { await GateModel.shared.tellServer() }
            let st = GateStore.read()
            if Gate.held(id, st) || st.lifting[id] != nil {
                return .failed("Couldn't reach server to lift opt-out.")
            }
            var anySent = false, anyKept: String? = nil
            for r in PHAssetResource.assetResources(for: asset) where UploadRequest.wanted(r) {
                switch await upload(asset, r, batch) {
                case .sent: anySent = true
                case .exists: break
                case .kept(let sha): anyKept = sha
                case .failed(let why): return .failed(why)
                }
            }
            if let sha = anyKept { return .kept(sha) }
            GateStore.update { Gate.sent(id, &$0) }
            return anySent ? .sent : .exists
        }

        do {
            guard let picked = try await item.loadTransferable(type: PickedFile.self) else {
                return .failed("Could not read picked photo.")
            }
            defer { try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent()) }
            let sha = try FileHash.sha256(picked.url)
            if Gate.refused(sha, GateStore.read()) {
                // Explicit user pick via PhotosPicker lifts any prior tombstone on the server first.
                GateStore.update { Gate.liftHash(sha, &$0) }
                await GateModel.shared.tellServer()
                if Gate.refused(sha, GateStore.read()) || GateStore.read().unsentLift.contains(sha.lowercased()) {
                    return .failed("Couldn't reach server to lift opt-out.")
                }
            }
            let fields = UploadRequest.Fields(
                created: Self.exifDate(picked.url),
                filename: picked.url.lastPathComponent,
                localIdentifier: item.itemIdentifier ?? sha
            )
            let req = UploadRequest.make(fields, batch: batch, sha256: sha)
            let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: picked.url)
            switch UploadRequest.answer(resp as? HTTPURLResponse) {
            case .stored:
                if let id = item.itemIdentifier { GateStore.update { Gate.sent(id, &$0) } }
                return .sent
            case .exists:
                if let id = item.itemIdentifier { GateStore.update { Gate.sent(id, &$0) } }
                return .exists
            case .refused(let why): return why == "opted_out" ? .kept(sha) : .exists
            case .failed(let code):
                return .failed("\(picked.url.lastPathComponent): server said \(code) \(String(decoding: data.prefix(120), as: UTF8.self))")
            }
        } catch {
            return .failed("Picked photo: \(error.localizedDescription)")
        }
    }

    private static func exifDate(_ url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let raw = (exif[kCGImagePropertyExifDateTimeOriginal] ?? exif[kCGImagePropertyExifDateTimeDigitized]) as? String
        else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        if let tz = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String {
            f.timeZone = TimeZone(identifier: "GMT" + tz) ?? .current
        } else {
            f.timeZone = .current
        }
        return f.date(from: raw)
    }
}
