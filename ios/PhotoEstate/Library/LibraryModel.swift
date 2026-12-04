import Foundation
import SwiftUI

/// What the grid shows: the photos, how they are grouped, and whether this is a new list (scroll to
/// the top) or the same list grown or refreshed (stay put).
struct GridData: Equatable {
    var tiles: [Tile] = []
    var grain = 7             // 0: one flat list (ranked); 7: by month; 10: by day
    var id = 0                // changes with every new list
    var reset = 0             // changes when the question changed, not just the answer
    var runs: [Run]? = nil    // the list's own sections, in order (an album's): these head it, not months or days

    /// A stretch of the list under one caption.
    struct Run: Equatable {
        let title: String
        let count: Int
    }

    static func == (a: GridData, b: GridData) -> Bool { a.id == b.id }
}

/// How far out the Library is zoomed, as in Photos: a card a year, a card a month, or every photo. A month's
/// card opens that month alone (`month`), which is a place of its own and not one of the bar's three.
enum Scale: String, Identifiable {
    case years, months, all, month
    static let bar: [Scale] = [.years, .months, .all]
    var id: String { rawValue }
    var title: String { switch self { case .years: "Years"; case .months: "Months"; case .all: "All"; case .month: "Month" } }
    var isCards: Bool { self == .years || self == .months }
}

/// One year's or one month's photos, as a card: its key ("2019", "2019-07"), the photo on the
/// front, how many and where.
struct Period: Identifiable, Equatable {
    let key: String
    let cover: Tile
    let count: Int
    let places: String
    var id: String { key }
    var back: Scale { key.count > 4 ? .months : .years }      // the view this card is in
}

/// Where the grid should scroll to: the section whose key starts with `key`. `id` changes with every ask.
struct Jump: Equatable {
    var key = ""
    var id = 0
}

/// Pre-fetches the first 120 tiles and decodes the top 36 thumbnails on a background thread starting at
/// `PhotoEstateApp.init()` (t = 0 ms), overlapping all SQLite & WebP work with SwiftUI's initial view mount.
enum LaunchHead {
    struct Ready: Sendable {
        let key: String
        let tiles: [Tile]
    }
    private static let lock = NSLock()
    private static var task: Task<Ready?, Never>?
    private static var finished: Ready?

    static func key(libScope: LibraryScope?, order: Order?, hideDups: Bool, hideShots: Bool) -> String {
        "\(libScope?.rawValue ?? "")|\(order?.rawValue ?? "")|\(hideDups)|\(hideShots)"
    }

    static func start() {
        let d = UserDefaults.standard
        let scale = Scale.bar.first { $0.rawValue == d.string(forKey: "view.scale") } ?? .all
        let order = d.string(forKey: "view.order").flatMap(Order.init(rawValue:))
        guard !scale.isCards && order != .best else { return }
        let hideDups = d.object(forKey: "view.hideDups") as? Bool ?? true
        let hideShots = d.object(forKey: "view.hideShots") as? Bool ?? true
        // Read cached member info directly from UserDefaults without touching MainActor.
        var libScope: LibraryScope? = nil
        var memberId: Int? = nil
        let privCount = d.integer(forKey: "gate.privateCount")
        let memberCount: Int = {
            guard let data = d.data(forKey: "gate.members"),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return 0 }
            return arr.count
        }()
        if (memberCount > 1 || privCount > 0),
           let data = d.data(forKey: "gate.me"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            memberId = (obj["id"] as? NSNumber)?.intValue
            let def = obj["defaultScope"] as? String ?? "everyone"
            libScope = def == "mine" ? .mine : .everyone
        }
        let k = key(libScope: libScope, order: order, hideDups: hideDups, hideShots: hideShots)
        var plan = Plan()
        if let libScope {
            switch libScope {
            case .everyone:
                if let mid = memberId {
                    plan.clauses.append(Clause(key: "scope",
                        sql: "p.priv IS NULL OR (p.sharers IS NOT NULL AND p.sharers != '[]' AND p.sharers != ?)",
                        args: ["[\(mid)]"]))
                } else {
                    plan.clauses.append(Clause(key: "scope", sql: "p.priv IS NULL", args: []))
                }
            case .mine:
                if let mid = memberId {
                    plan.clauses.append(Clause(key: "scope",
                        sql: "EXISTS (SELECT 1 FROM tags t WHERE t.kind='sharer' AND t.name=? AND t.id=p.id)",
                        args: [String(mid)]))
                }
            case .private:
                plan.clauses.append(Clause(key: "scope", sql: "p.priv IS NOT NULL", args: []))
            }
        }
        let old = order == .old
        let p = plan
        let t = Task.detached(priority: .userInitiated) { () -> Ready? in
            LaunchPerf.mark("launchHead.sql.start", onlyOnce: true)
            var head = await Catalog.shared.tiles(p, oldFirst: old, hideDups: hideDups, hideShots: hideShots, limit: 120)
            LaunchPerf.mark("launchHead.sql.done (\(head.count))", onlyOnce: true)
            guard !head.isEmpty else { return nil }
            if !hideDups { for i in head.indices where head[i].stack != 0 { head[i].stack = 0; head[i].stackLive = false } }
            await ImageStore.shared.prewarm(Array(head.prefix(36).map(\.sha)))
            let r = Ready(key: k, tiles: head)
            lock.lock(); finished = r; lock.unlock()
            LaunchPerf.mark("launchHead.ready (\(head.count))", onlyOnce: true)
            return r
        }
        lock.lock(); task = t; lock.unlock()
    }

    /// Synchronous grab if already finished before `LibraryModel.init`!
    static func takeReady(matching k: String) -> [Tile]? {
        lock.lock(); defer { lock.unlock() }
        guard let f = finished, f.key == k else { return nil }
        finished = nil
        task = nil
        return f.tiles
    }

    /// Async grab if still running (completes in a few ms).
    static func awaitReady(matching k: String) async -> [Tile]? {
        lock.lock()
        if let f = finished {
            finished = nil; task = nil; lock.unlock()
            return f.key == k ? f.tiles : nil
        }
        let t = task
        task = nil
        lock.unlock()
        guard let r = await t?.value, r.key == k else { return nil }
        return r.tiles
    }
}

/// The Library tab's state: the question (`query`) and its answer (`grid`).
///
/// Browsing, filters, names, places and dates are answered from the phone's catalog, online or not.
/// Describing a photo ("dog in the snow") and "More like this" rank by what photos look like, which
/// needs the image model on the server; without the server, a description falls back to matching its
/// words against names, places, albums, captions and file names.
@MainActor
final class LibraryModel: ObservableObject {
    @Published var query = Query() { didSet { if query != oldValue { reload(reset: true) } } }
    @Published private(set) var grid = GridData()
    @Published private(set) var plan = Plan()
    @Published private(set) var title = "Library"
    @Published private(set) var subtitle = ""
    @Published private(set) var notice: String?
    /// How much the list shows, what the view options hide and the order it is in, as rows for the settings
    /// page: the Library says none of this under its own title, where it was noise above the photos.
    @Published private(set) var facts: [(label: String, value: String)] = []
    @Published private(set) var ranked = false
    @Published private(set) var loading = true
    @Published private(set) var order = Order.new
    /// The order in words when it is not the one this list would have anyway ("best first"), for the line
    /// under the title and the mark on the view button.
    @Published private(set) var orderNote: String?
    /// Has the server said which photos are best: without that there is no "Best first" to offer.
    @Published private(set) var hasBest = false
    @Published private(set) var canGoBack = false
    @Published private(set) var vocab = Vocab()
    @Published private(set) var trips: [Trip] = []
    @Published var hideDups = UserDefaults.standard.object(forKey: "view.hideDups") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hideDups, forKey: "view.hideDups"); reload(reset: false) }
    }
    /// Browsing and filtering only: a described search ("boarding pass") still finds screenshots.
    @Published var hideShots = UserDefaults.standard.object(forKey: "view.hideShots") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hideShots, forKey: "view.hideShots"); reload(reset: false) }
    }
    @Published var scale = Scale.bar.first { $0.rawValue == UserDefaults.standard.string(forKey: "view.scale") } ?? .all {
        didSet { if Scale.bar.contains(scale) { UserDefaults.standard.set(scale.rawValue, forKey: "view.scale") } }
    }
    /// The month showing when `scale` is `month` ("2019-07"), and its photos: the library's own list from
    /// where the month starts to where it ends, so its order is the Library's order (best first is this
    /// month's best first).
    @Published private(set) var monthKey: String?
    @Published private(set) var monthGrid = GridData()
    @Published private(set) var monthTitle = ""
    @Published private(set) var monthSubtitle = ""
    @Published private(set) var monthFooter: GridFooter?
    @Published private(set) var years: [Period] = []
    @Published private(set) var months: [Period] = []
    @Published private(set) var jump = Jump()
    /// The cards tapped to get here, oldest first: what a swipe from the left edge goes back through.
    @Published private(set) var trail: [Period] = []
    /// Where Years or Months opens: the first card whose key starts with this.
    @Published private(set) var anchor: String?

    /// Years, Months or All from the bar: a fresh start, nothing to go back to.
    func pick(_ s: Scale) {
        trail = []
        anchor = nil
        withAnimation(.snappy(duration: 0.25)) { scale = s }
    }

    /// One step back, like a browser: to the view the last card was tapped in, at that card.
    func retrace() {
        guard let p = trail.popLast() else { return }
        anchor = p.key
        scale = p.back
    }
    @Published var rowHeight = UserDefaults.standard.object(forKey: "view.rowHeight") as? Double ?? 128 {
        didSet { UserDefaults.standard.set(rowHeight, forKey: "view.rowHeight") }
    }

    /// The Library remembers the order chosen for it, like the other view options. Search does not: what is
    /// asked for there has its own natural order (a trip from its start, a stack best first).
    private let remembersOrder: Bool
    private var scopePicked = false

    init(remembersOrder: Bool = false) {
        self.remembersOrder = remembersOrder
        if remembersOrder {
            query.order = UserDefaults.standard.string(forKey: "view.order").flatMap(Order.init(rawValue:))
            let gate = GateModel.shared
            if gate.members.count > 1 || gate.privateCount > 0, let me = gate.me {
                query.libScope = me.defaultScope == "mine" ? .mine : .everyone
                title = libraryTitle(for: query)
            }
            // If LaunchHead already finished during app startup, populate the grid synchronously BEFORE first layout!
            let k = LaunchHead.key(libScope: query.libScope, order: query.order, hideDups: hideDups, hideShots: hideShots)
            if let ready = LaunchHead.takeReady(matching: k) {
                grid = GridData(tiles: ready, grain: 7, id: 1, reset: 0)
                matching = ready.count
                total = ready.count
                loading = false
                LaunchPerf.mark("libraryModel.init.syncHit (\(ready.count))", onlyOnce: true)
            }
        }
    }

    /// Apply the member's server default scope (`mine` for non-stewards, `everyone` for stewards)
    /// once multiplayer membership is known, without overriding a scope the member already picked.
    func syncDefaultScope() {
        guard remembersOrder, !scopePicked else { return }
        let gate = GateModel.shared
        guard gate.members.count > 1 || gate.privateCount > 0, let me = gate.me else { return }
        let want: LibraryScope = me.defaultScope == "mine" ? .mine : .everyone
        if query.libScope != want {
            var q = query
            q.libScope = want
            q.sharer = nil
            if q.isEmpty { title = libraryTitle(for: q) }
            query = q
        }
    }

    /// Switch the Library's multiplayer scope (`everyone`, `mine`, `private`) or contributor filter.
    /// Updates the heading immediately so it transitions in sync with the scope pill.
    func setScope(_ scope: LibraryScope, sharer: Int? = nil) {
        scopePicked = true
        var q = query
        q.libScope = scope
        q.sharer = scope == .everyone ? sharer : nil
        if q.isEmpty { title = libraryTitle(for: q) }
        query = q
    }

    private func libraryTitle(for q: Query) -> String {
        let gate = GateModel.shared
        if let sid = q.sharer, let m = gate.members.first(where: { $0.id == sid }) {
            return "Shared by \(m.name)"
        } else if q.libScope == .private {
            return "Private to you"
        } else if q.libScope == .mine {
            return gate.me.map { "\($0.name)’s Library" } ?? "My Library"
        } else if q.libScope == .everyone && gate.members.count > 1 {
            return "Family Estate"
        }
        return "Library"
    }

    /// The order picked in the view menu.
    func setOrder(_ o: Order) {
        if remembersOrder { UserDefaults.standard.set(o.rawValue, forKey: "view.order") }
        var q = query
        q.order = o
        query = q
    }

    private var gen = 0
    private var history: [Query] = []
    private var vocabRevision = -1
    private var served: [String: Photo] = [:]     // rows the server sent with a ranked answer
    private var next: Int?                        // where the server's ranked list continues
    private var matching = 0
    private var pending = 0                       // of those, on this iPhone only
    private var total = 0                         // what the question selects with nothing hidden: for "of N"
    private var loadingMore = false

    // MARK: changing the question

    /// Replace the question, remembering the old one for Back.
    func go(_ q: Query) {
        guard q != query else { return }
        history.append(query)
        if history.count > 30 { history.removeFirst() }
        canGoBack = true
        query = q
    }

    func back() {
        guard let q = history.popLast() else { return }
        canGoBack = !history.isEmpty
        query = q
    }

    func clear() { go(Query()) }

    /// A year's card opens its months; a month's card opens that month, alone.
    func open(_ p: Period) {
        Haptics.tap()
        trail.append(p)
        anchor = p.key
        let month = p.key.count > 4
        if month {
            monthKey = p.key
            remonth(reset: true)
        }
        withAnimation(.snappy(duration: 0.25)) { scale = month ? .month : .months }
    }

    /// The month before or after, in this one's place: Back is still the Months, at the month now showing.
    func goMonth(_ key: String) {
        guard scale == .month, key != monthKey else { return }
        monthKey = key
        anchor = key
        if let last = trail.last, last.key.count > 4, let p = months.first(where: { $0.key == key }) { trail[trail.count - 1] = p }
        remonth(reset: true)
    }

    /// The month showing, cut again from the library's list: it changed, or another month was asked for.
    private func remonth(reset: Bool) {
        guard let key = monthKey else { return }
        let tiles = grid.tiles.filter { $0.when.hasPrefix(key) }
        monthSeq += 1
        monthGrid = GridData(tiles: tiles, grain: 0, id: monthSeq, reset: monthGrid.reset + (reset ? 1 : 0))
        let card = months.first { $0.key == key }
        monthTitle = Dates.heading(key)
        let n = tiles.isEmpty ? "No photos" : "\(tiles.count.formatted()) \(tiles.count == 1 ? "photo" : "photos")"
        monthSubtitle = [card?.places ?? "", n, order == .best ? "best first" : order == .old ? "oldest first" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let keys = months.map(\.key).sorted()
        let i = keys.firstIndex(of: key) ?? keys.firstIndex { $0 > key } ?? keys.count
        let here = i < keys.count && keys[i] == key
        monthFooter = GridFooter(before: i > 0 ? keys[i - 1] : nil, after: i + (here ? 1 : 0) < keys.count ? keys[i + (here ? 1 : 0)] : nil)
    }
    private var monthSeq = 0

    func search(_ text: String) {
        var q = query
        q.text = text.trimmingCharacters(in: .whitespaces)
        q.plain = false
        q.similar = nil
        go(q)
    }

    func toggle(_ f: Facet, _ value: String) {
        var q = query
        q.toggle(f, value)
        query = q                                  // refining: not a step to go Back through
    }

    func photo(_ sha: String) async -> Photo? {
        if LocalPhotos.id(sha) != nil { return LocalPhotos.shared.photo(sha) }
        if let p = await Catalog.shared.photo(sha) { return p }
        return served[sha]
    }

    // MARK: answering it

    private var started = false

    func ensureLoaded() {
        // If LaunchHead finished between Router.init (~60ms) and LibraryView.onAppear (~110ms), adopt it synchronously
        // so GridView paints crisp photos on its very first layout pass with zero empty frame.
        if remembersOrder && grid.tiles.isEmpty {
            let k = LaunchHead.key(libScope: query.libScope, order: query.order, hideDups: hideDups, hideShots: hideShots)
            if let ready = LaunchHead.takeReady(matching: k) {
                grid = GridData(tiles: ready, grain: 7, id: grid.id + 1, reset: grid.reset)
                matching = ready.count
                total = ready.count
                loading = false
                LaunchPerf.mark("ensureLoaded.syncHit (\(ready.count))", onlyOnce: true)
            }
        }
        if !started { reload(reset: false) }
    }

    func catalogChanged() { reload(reset: false) }

    func reload(reset: Bool) {
        started = true
        gen += 1
        let g = gen
        loading = true
        next = nil                                 // the old list's place: no page is fetched from it while this loads
        Task {
            let rev = SyncEngine.shared.revision
            let q = query
            if vocabRevision != rev {
                if q.order == .best { hasBest = await Catalog.shared.hasBest() }
                if !q.text.isEmpty {
                    vocab = await Catalog.shared.vocab()
                    trips = await Catalog.shared.trips()
                    hasBest = await Catalog.shared.hasBest()
                    vocabRevision = rev
                }
            }
            guard g == gen else { return }
            var plan = Reader.plan(q, vocab, memberId: GateModel.shared.me?.id)
            var tiles: [Tile] = []
            var note: String?
            var isRanked = false
            var pending = 0
            let scope = await Catalog.shared.scope(plan)
            // A stack shows its best photo first; an event or a trip reads from its start; anything else, newest first.
            let usual: Order = q.stack != nil ? .best : scope != nil ? .old : .new
            var order = (q.order == .match ? nil : q.order) ?? usual       // `match` is only for a described search
            if order == .best && !hasBest { order = scope != nil || q.stack != nil ? .old : .new }
            let old = order == .old
            let collapse = hideDups && q.stack == nil       // a stack's own photos are never behind one another
            var grain = 7
            let flat = order == .best && !q.isEmpty      // not in time order: no months or days to head
            if scope != nil { grain = 10 }
            else if let a = q.from, let b = q.to, b - a <= 1 { grain = 10 }
            var needsTotal = false
            var didHead = false
            if q.similar != nil || !plan.text.isEmpty {
                do {
                    let page = try await Remote.search(q, cursor: 0, dedupe: collapse)
                    guard g == gen else { return }
                    SyncEngine.shared.markOnline(true)
                    served = Dictionary(page.photos.map { ($0.sha, $0) }, uniquingKeysWith: { a, _ in a })
                    tiles = page.photos.map(LibraryModel.tile)
                    next = page.next
                    matching = page.matching
                    total = matching
                    plan.text = page.text; plan.names = page.names; plan.places = page.places
                    isRanked = true
                    // The server chose the photos (what matches the words) and their order: closest match first,
                    // or the best of them first if that was asked for. "More like this" is by likeness only.
                    order = q.order == .best && hasBest && q.similar == nil ? .best : .match
                } catch {
                    guard g == gen else { return }
                    SyncEngine.shared.markOnline(false)
                    next = nil
                    if q.similar != nil {
                        note = "“More like this” compares what photos look like, which needs your server. It isn't reachable right now."
                    } else {
                        tiles = await Catalog.shared.tiles(plan, oldFirst: old, hideDups: false, words: Reader.match(plan.text) ?? "\"\"")
                        if order == .best { tiles = LibraryModel.bestFirst(tiles, within: nil) }
                        note = "Offline: showing photos whose people, places, albums, captions or file names contain “\(plan.text)”. Finding photos by what's in them needs your server."
                    }
                    matching = tiles.count
                    total = matching
                }
            } else {
                let mine = LocalPhotos.shared.tiles(for: q, hideShots: hideShots)        // on this iPhone, not yet on the server
                // Stage 1 (instant first paint): reuse `LaunchHead` if running from t=0ms, else pull only
                // the first 120 rows off the `photos_when` index and batch-decode the top 36 thumbnails.
                // Skip Stage 1 on in-place refreshes (`!reset && !grid.tiles.isEmpty`) so an already-populated
                // 82k-tile grid never briefly shrinks to 120 tiles when `LocalPhotos` or `SyncEngine` refreshes.
                let bigEnoughForHead = q.sharer == nil || (GateModel.shared.members.first(where: { $0.id == q.sharer })?.count ?? 0) > 500
                let wantsHead = (grid.tiles.isEmpty || reset) && !scale.isCards && order != .best && bigEnoughForHead
                if wantsHead {
                    let k = LaunchHead.key(libScope: q.libScope, order: q.order, hideDups: hideDups, hideShots: hideShots)
                    var head: [Tile]
                    if q.isEmpty && q.sharer == nil, let pre = await LaunchHead.awaitReady(matching: k) {
                        head = pre
                    } else if !reset && !grid.tiles.isEmpty {
                        head = []
                        didHead = true
                    } else {
                        LaunchPerf.mark("reload.head.sql.start", onlyOnce: true)
                        head = await Catalog.shared.tiles(plan, oldFirst: old, hideDups: collapse, hideShots: hideShots, limit: 120)
                        LaunchPerf.mark("reload.head.sql.done (\(head.count))", onlyOnce: true)
                        if !head.isEmpty {
                            await ImageStore.shared.prewarm(Array(head.prefix(36).map(\.sha)))
                        }
                    }
                    head = mergeByTime(head, mine, oldFirst: old)
                    if head.count > 120 { head = Array(head.prefix(120)) }
                    if !collapse { for i in head.indices where head[i].stack != 0 { head[i].stack = 0; head[i].stackLive = false } }
                    guard g == gen else { return }
                    if !head.isEmpty {
                        self.plan = plan
                        ranked = false
                        self.order = order
                        let said = order == usual
                        orderNote = said ? nil : order == .old ? "oldest first" : "newest first"
                        notice = nil
                        self.pending = mine.count
                        grid = GridData(tiles: head, grain: grain, id: grid.id + 1, reset: grid.reset + (reset ? 1 : 0))
                        LaunchPerf.mark("reload.head.published (\(head.count))", onlyOnce: true)
                        matching = head.count
                        total = head.count
                        describe(q, plan, scope)
                        loading = false
                        didHead = true
                    }
                } else if !reset && !grid.tiles.isEmpty && grid.tiles.count <= 120 {
                    didHead = true
                }
                // Stage 2: fetch the full list seamlessly behind the already-painted first screen.
                LaunchPerf.mark("reload.full.sql.start", onlyOnce: true)
                tiles = await Catalog.shared.tiles(plan, oldFirst: old, hideDups: collapse, hideShots: hideShots)
                LaunchPerf.mark("reload.full.sql.done (\(tiles.count))", onlyOnce: true)
                tiles = mergeByTime(tiles, mine, oldFirst: old)
                // Best first is per view: in the whole library it is the best of each month, the months in order as
                // ever; in anything asked for (a person, a trip, a year, a stack) it is the best of all of it.
                if order == .best { tiles = LibraryModel.bestFirst(tiles, within: q.isEmpty ? 7 : nil) }
                pending = mine.count
                next = nil
                matching = tiles.count
                total = matching
                needsTotal = collapse || hideShots
            }
            guard g == gen else { return }
            // The count on a tile says "there are more behind this one": not so when stacks are spread out.
            if !collapse { for i in tiles.indices where tiles[i].stack != 0 { tiles[i].stack = 0; tiles[i].stackLive = false } }
            self.plan = plan
            ranked = isRanked
            self.order = order
            let said = isRanked ? order == .match : order == usual
            orderNote = said ? nil : order == .best ? (q.isEmpty ? "best first in each month" : "best first") : order == .old ? "oldest first" : "newest first"
            notice = note
            self.pending = pending
            if isRanked || flat { grain = 0 }
            grid = GridData(tiles: tiles, grain: grain, id: grid.id + 1, reset: grid.reset + (reset && !didHead ? 1 : 0))
            describe(q, plan, scope)
            loading = false
            // For local person searches that include videos, enrich video tiles with the exact timestamp where
            // the person appears (`/api/moments`) so tapping a video jumps right to that moment.
            if !isRanked, tiles.contains(where: \.video) {
                let typedPeople = plan.applied.compactMap { f -> String? in
                    let low = f.lowercased()
                    if low.hasPrefix("person:") { return String(f.dropFirst(7)) }
                    if low.hasPrefix("people:") { return String(f.dropFirst(7)) }
                    return nil
                }
                let wantPeople = Array(Set(q.picked(.person) + plan.names + typedPeople)).filter { !$0.isEmpty }
                if !wantPeople.isEmpty {
                    let wantGen = g
                    Task { @MainActor in
                        let moments = await Remote.moments(people: wantPeople)
                        guard wantGen == self.gen, !moments.isEmpty else { return }
                        var updated = self.grid.tiles
                        var changed = false
                        for i in updated.indices where updated[i].video && updated[i].at <= 0 {
                            if let t = moments[updated[i].sha], t > 0 {
                                updated[i].at = t
                                changed = true
                            }
                        }
                        if changed {
                            self.grid = GridData(tiles: updated, grain: self.grid.grain, id: self.grid.id + 1, reset: self.grid.reset)
                        }
                    }
                }
            }
            // Compute period cards, unhidden totals, and search vocab off the main actor so animations stay at 120fps.
            let snapTiles = tiles
            let wantPeriods = !isRanked && !flat
            if wantPeriods || needsTotal || vocabRevision != rev {
                let localTotal = needsTotal ? LocalPhotos.shared.tiles(for: q).count : 0
                let planSnap = plan
                let needVocab = vocabRevision != rev
                async let computedPeriods: ([Period], [Period])? = wantPeriods
                    ? Task.detached(priority: .userInitiated) { (LibraryModel.periods(snapTiles, 4), LibraryModel.periods(snapTiles, 7)) }.value
                    : nil
                async let rawTotal: Int? = needsTotal ? Catalog.shared.count(planSnap) : nil
                async let loadedVocab: (Vocab, [Trip], Bool)? = needVocab
                    ? (await Catalog.shared.vocab(), await Catalog.shared.trips(), await Catalog.shared.hasBest()) : nil
                let (p, ct, vt) = await (computedPeriods, rawTotal, loadedVocab)
                guard g == gen else { return }
                if let (v, tr, hb) = vt {
                    vocab = v
                    trips = tr
                    hasBest = hb
                    vocabRevision = rev
                }
                if let (ys, ms) = p {
                    years = ys
                    months = ms
                    remonth(reset: false)
                }
                if let ct {
                    total = ct + localTotal
                    describe(q, plan, scope)
                }
            } else {
                remonth(reset: false)
            }
        }
    }

    /// The grid is near the end of a ranked list: fetch the server's next page.
    func loadMore() {
        guard ranked, let cursor = next, !loadingMore else { return }
        loadingMore = true
        let g = gen
        Task {
            defer { loadingMore = false }
            // Only onto the list it was asked for, still at the place it was asked from.
            guard let page = try? await Remote.search(query, cursor: cursor, dedupe: hideDups), g == gen, next == cursor else { return }
            for p in page.photos { served[p.sha] = p }
            next = page.next
            var more = page.photos.map(LibraryModel.tile)
            if !(hideDups && query.stack == nil) { for i in more.indices { more[i].stack = 0; more[i].stackLive = false } }
            grid = GridData(tiles: grid.tiles + more, grain: 0, id: grid.id + 1, reset: grid.reset)
        }
    }

    /// Can an album be made of the answer showing: it has photos the server holds, and it has an end ("More like
    /// this" has none: it is every photo, by likeness).
    var albumable: Bool { !loading && !query.isEmpty && query.similar == nil && grid.tiles.contains { !$0.isLocal } }

    /// What to call an album of this answer: the question, in words.
    var albumTitle: String { title.trimmingCharacters(in: CharacterSet(charactersIn: "“”")) }

    /// Every photo of the answer showing, in its order: not only those loaded so far. Photos that are on this
    /// iPhone only are left out, as the server has not got them to put in an album.
    func everySha() async throws -> [String] {
        let q = query, g = gen
        var shas = grid.tiles.filter { !$0.isLocal }.map(\.sha)
        var cursor = ranked ? next : nil
        while let at = cursor {
            let page = try await Remote.search(q, cursor: at, dedupe: hideDups && q.stack == nil)
            guard g == gen else { throw CancellationError() }      // the question changed meanwhile
            shas += page.photos.map(\.sha)
            cursor = page.next
        }
        return shas
    }

    /// The best photos first (ties keep their order). `within` 7: inside each month only, for a list in time
    /// order, so the months stay where they are.
    static func bestFirst(_ tiles: [Tile], within grain: Int?) -> [Tile] {
        // Sorted by place, not in place: Swift's sort is not promised to keep ties in order.
        func sorted(_ run: ArraySlice<Tile>) -> [Tile] {
            run.enumerated().sorted { a, b in a.element.best != b.element.best ? a.element.best > b.element.best : a.offset < b.offset }.map(\.element)
        }
        guard let grain else { return sorted(tiles[...]) }
        var out: [Tile] = []
        out.reserveCapacity(tiles.count)
        var i = 0
        while i < tiles.count {
            let key = tiles[i].when.prefix(grain)
            var j = i + 1
            while j < tiles.count, tiles[j].when.prefix(grain) == key { j += 1 }
            out += sorted(tiles[i..<j])
            i = j
        }
        return out
    }

    /// The photos grouped by year (`grain` 4) or month (7), in the list's order. The card's photo is a
    /// favourite if there is one, a landscape one if not; among those the best one, or the one nearest
    /// the middle of the stretch when the server has not said which photos are best.
    nonisolated static func periods(_ tiles: [Tile], _ grain: Int) -> [Period] {
        var out: [Period] = []
        var i = 0
        while i < tiles.count {
            let key = tiles[i].when.prefix(grain)
            var j = i
            var cities: [Substring: Int] = [:]
            while j < tiles.count, tiles[j].when.prefix(grain) == key {
                if let city = tiles[j].city {
                    let c = city.firstIndex(of: ",").map { city[..<$0] } ?? city[...]
                    cities[c, default: 0] += 1
                }
                j += 1
            }
            if key.count == grain {                          // undated photos have no year or month
                let mid = (i + j) / 2
                var best = i, score = (-1, -Float.infinity, -Int.max)
                for k in i..<j {
                    let t = tiles[k]
                    let s = ((t.fav ? 2 : 0) + (t.ar >= 1.2 && t.ar <= 1.9 ? 1 : 0), t.best, -abs(k - mid))
                    if s > score { score = s; best = k }
                }
                let top = cities.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(grain == 4 ? 3 : 2).map { String($0.key) }
                out.append(Period(key: String(key), cover: tiles[best], count: j - i, places: top.joined(separator: " · ")))
            }
            i = j
        }
        return out
    }

    /// A count for the Library's heading, near enough: 81K, 8.1K, 950.
    static func about(_ n: Int) -> String {
        let r = n >= 10_000 ? (n + 500) / 1000 * 1000 : n >= 1000 ? (n + 50) / 100 * 100 : n
        return r.formatted(.number.notation(.compactName))
    }

    private static func tile(_ p: Photo) -> Tile { Tile(p) }

    private func describe(_ q: Query, _ plan: Plan, _ scope: Scope?) {
        // What the view options hide (near-identical shots, screenshots) is said, so a count never reads as less than there is.
        let hidden = max(total - matching, 0)
        let noun = { (k: Int) in q.videos ? (k == 1 ? "video" : "videos") : k == 1 ? "photo" : "photos" }
        let n = hidden > 0 ? "\(matching.formatted()) of \(total.formatted()) \(noun(total)) · \(hidden.formatted()) hidden"
                           : "\(matching.formatted()) \(noun(matching))"
        let both = { (xs: [String], word: String) -> String in
            xs.count > 1 ? xs.dropLast().joined(separator: ", ") + " \(word) " + xs.last! : xs.first ?? ""
        }
        let who = both(plan.names, "&"), place = both(plan.places, "or")
        let reading = [who, place.isEmpty ? "" : (who.isEmpty ? "" : "in ") + place].filter { !$0.isEmpty }.joined(separator: " ")
        var parts: [String] = []
        if !reading.isEmpty && plan.text.isEmpty {
            title = reading; parts = [n]
        } else if q.similar != nil {
            title = "More like this"; parts = ["Closest in look and subject"]
        } else if !plan.text.isEmpty {
            title = "“\(plan.text)”"
            parts = [matching == 0 ? "No matches" : ranked ? "\(n), \(order == .best ? "the closest matches, your best first" : "best match first")" : n]
            if !reading.isEmpty { parts.insert([who.isEmpty ? "" : "with \(who)", place.isEmpty ? "" : "in \(place)"].filter { !$0.isEmpty }.joined(separator: ", "), at: 0) }
        } else if q.stack != nil {
            title = "Stack of \(matching.formatted())"
            parts = ["Near-identical shots taken together"] + (order == .best && orderNote == nil ? ["best first"] : [])
        } else if let scope {
            title = scope.title.replacingOccurrences(of: "Trip to ", with: ""); parts = [Dates.span(scope.start, scope.end), n]
        } else if q.isFiltered {
            let places = (q.picked(.city) + q.picked(.region) + q.picked(.country)).map { $0.split(separator: ",").first.map(String.init) ?? $0 }
            var range = ""
            if q.from != nil || q.to != nil { range = Dates.range(q.from, q.to) }
            let bits = [q.picked(.person).joined(separator: " & "), places.joined(separator: ", "), q.picked(.album).joined(separator: ", "),
                        (q.picked(.camera) + q.picked(.lens)).joined(separator: ", "), range].filter { !$0.isEmpty }
            title = bits.isEmpty ? (q.fav && q.videos ? "Favourite videos" : q.fav ? "Favourites" : q.videos ? "Videos" : "Photos")
                                 : bits.joined(separator: " · ")
            parts = [n] + (q.fav && !bits.isEmpty ? ["favourites"] : []) + (q.videos && !bits.isEmpty ? ["videos"] : [])
        } else {
            title = libraryTitle(for: q)
            parts = hidden > 0 ? ["\(LibraryModel.about(matching)) of \(LibraryModel.about(total)) photos", "\(LibraryModel.about(hidden)) hidden"]
                               : ["\(LibraryModel.about(matching)) photos"]
        }
        facts = [("Showing", hidden > 0 ? "\(matching.formatted()) of \(total.formatted()) photos" : "\(matching.formatted()) \(noun(matching))")]
            + (hidden > 0 ? [("Hidden by the view options", hidden.formatted())] : [])
            + [("Order", order == .best ? (q.isEmpty ? "Best first in each month" : "Best first") : order == .old ? "Oldest first" : "Newest first")]
        parts += plan.applied
        if let orderNote, !ranked { parts.append(orderNote) }      // a ranked list has said its order already
        if pending > 0 { parts.append("\(pending.formatted()) not uploaded") }
        subtitle = parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Where the app is, and the lists it shows: the whole library in time order, the albums, and whatever
/// was asked for. Anything that names a set of photos (a place in a photo's details, "More like this")
/// goes through `find`, which shows that set in Search.
@MainActor
final class Router: ObservableObject {
    enum Tab: Hashable { case library, albums, inbox, search }
    @Published var tab = Tab.library
    let library = LibraryModel(remembersOrder: true)
    let albums = AlbumsModel()
    let search = LibraryModel()

    init() {
        LaunchPerf.mark("router.init")
        library.ensureLoaded()      // overlap first-screen SQLite head + thumbnail prewarm with initial view mount
    }

    func find(_ q: Query) {
        search.go(q)
        tab = .search
    }
}

/// Catalog times are local wall-clock strings ("2019-07-14T12:22:33"); these turn them into words.
enum Dates {
    private static let utc = TimeZone(identifier: "UTC")!
    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.timeZone = utc
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }
    private static let month = formatter("MMMMyyyy"), day = formatter("EEEEdMMMMyyyy"), short = formatter("dMMMyyyy")
    private static let full = formatter("EEEEdMMMMyyyy"), time = formatter("jmm")

    static func date(_ s: String) -> Date? {
        let p = s.prefix(19).split(whereSeparator: { "-T: ".contains($0) }).compactMap { Int($0) }
        guard p.count >= 2 else { return nil }
        var c = DateComponents()
        c.year = p[0]; c.month = p[1]; c.day = p.count > 2 ? p[2] : 1
        c.hour = p.count > 3 ? p[3] : 0; c.minute = p.count > 4 ? p[4] : 0; c.second = p.count > 5 ? p[5] : 0
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: c)
    }

    /// A section's heading from its key: "2019-07" or "2019-07-14".
    static func heading(_ key: String) -> String {
        guard let d = date(key) else { return "Undated" }
        return (key.count > 7 ? day : month).string(from: d)
    }

    private static let shortMonth = formatter("MMMyyyy"), shortDay = formatter("dMMMyyyy")
    /// For the scrubber: "Jul 2019", or "14 Jul 2019" for a day.
    static func short(_ key: String) -> String { date(key).map { (key.count > 7 ? shortDay : shortMonth).string(from: $0) } ?? "Undated" }

    static func long(_ s: String) -> String { date(s).map { full.string(from: $0) } ?? "Undated" }
    static func clock(_ s: String) -> String { s.count >= 16 ? (date(s).map { time.string(from: $0) } ?? "") : "" }
    static func brief(_ s: String) -> String { date(s).map { short.string(from: $0) } ?? "" }

    static func span(_ a: String, _ b: String) -> String {
        let x = brief(a), y = brief(b)
        return x == y || y.isEmpty ? x : "\(x) – \(y)"
    }

    static func monthName(_ ym: Int) -> String { date(Query.month(ym)).map { month.string(from: $0) } ?? "" }

    static func range(_ from: Int?, _ to: Int?) -> String {
        switch (from, to) {
        case let (a?, b?) where a == b: return monthName(a)
        case let (a?, b?) where a % 12 == 0 && b == a + 11: return String(a / 12)
        case let (a?, b?): return "\(monthName(a)) – \(monthName(b))"
        case let (a?, nil): return "Since \(monthName(a))"
        case let (nil, b?): return "Until \(monthName(b))"
        default: return ""
        }
    }
}
