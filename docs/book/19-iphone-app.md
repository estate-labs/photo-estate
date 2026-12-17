# 19. The iPhone app

Chapters 1-18 describe a server and a web page. The web page works on a phone (chapter 13), but it is
a window onto the server: with no network there is nothing in it. The iPhone app in
[`ios/`](../../ios/) is the other half of the idea. It keeps **its own copy of the catalog**, a
thumbnail of every photo and the full-screen photos you ask for, so the library scrolls, filters and
searches on a plane, and it sends the photos you take back to the server. This chapter is the map;
chapters 20-24 take it apart.

## Two jobs, one server

```mermaid
flowchart LR
    subgraph Phone["iPhone"]
      direction TB
      CAT[("catalog.db<br/>a replica of the catalog")]
      TH[("thumbs.db<br/>every thumbnail")]
      FULL["full/preview, full/large<br/>kept photos, size-capped"]
      UI["Library, Albums, Inbox and Search<br/>(SwiftUI + UIKit)"]
      EXT["Upload extension<br/>(iOS 27 background upload)"]
      UI --> CAT & TH & FULL
    end
    subgraph Mac["Your server (embed.py serve)"]
      SYN["GET /api/sync"]
      IMG["GET /thumb /preview /large /original /video"]
      SRCH["GET /api/search /api/similar"]
      UPL["PUT or POST /api/upload"]
      INB[("inbox folder<br/>then ingest-iphone.sh")]
      UPL --> INB
    end
    CAT <-->|"what changed since my cursor"| SYN
    TH & FULL <-->|"fetched once, kept"| IMG
    UI -.->|"only to rank by look"| SRCH
    EXT -->|"each new photo, even with the app closed"| UPL
```

The phone talks to the server over exactly the same HTTP API as the web page (appendix B), reached the
same way (Tailscale; chapter 16). It adds one endpoint, `/api/sync`, and uses the upload endpoint that
chapter 16 describes.

| Job | What the phone does | Chapter |
|---|---|---|
| **Look** | Keeps a read-only replica of the catalog, current to the last sync | [20](20-sync.md) |
| **Find** | Reads a typed search the way the server does and answers it from the replica | [21](21-offline-search.md) |
| **Show** | Keeps thumbnails and chosen full-screen photos on the phone | [22](22-photos-on-the-phone.md) |
| **Draw** | A native grid, viewer and search page | [23](23-native-interface.md) |
| **Send** | Uploads new photos, in the background | [24](24-uploading.md) |

## Why native, and why a copy

The web app's [service worker](13-photo-app.md) can show a friendly "Can't reach your photos" page, but
it cannot show photos: a library of 100,000 thumbnails does not fit what a browser promises to keep.
A native app can hold gigabytes in its own folder and decide what to evict. Two further things only a
native app can do: **upload from the camera roll in the background**, with the app closed (the whole
of chapter 24), and run a UIKit collection view whose layout is arithmetic, so a 100,000-photo library
scrolls at the screen's frame rate.

The cost of a copy is that it can be wrong. The design makes that cheap:

> **The server is the only writer. The phone is a read-only replica.** There is nothing to merge, so
> there are no conflicts to resolve, and the replica can always be thrown away and fetched again.

This is the same stance as the archive itself (chapter 1: files are only added, never modified). The
phone never writes its copy. When you make a photo a favourite or an album from a search on the phone,
the phone asks the server to do it ([API.swift](../../ios/PhotoEstate/Catalog/API.swift); chapter 26),
and learns the result on its next sync, like anything decided on the Mac. With no network those
buttons say so and do nothing. Everything in the app's folder is marked **excluded from iCloud backup**, because the
server has all of it.

## The pieces

```
ios/
  project.yml            the real project: the app and the upload extension (xcodegen)
  project-sim.yml        the app alone, for a Simulator older than the extension needs (iOS 27)
  Shared/                Server.swift (the address), UploadRequest.swift, ExtensionStatus.swift,
                         PhoneGate.swift (the phone gate's rules and its state, shared with the extension)
  UploadExtension/       the background upload extension: queues a job per new photo (or, under a
                         review policy, records it for the Inbox)
  Tests/                 main.swift and run.sh: the phone gate's unit tests, compiled and run on the Mac
  PhotoEstate/
    PhotoEstateApp, ContentView        four tabs: Library, Albums, Inbox and Search
    Gate/      GateModel, InboxView               the Inbox tab, the phone gate (chapter 24), who I am
    Design.swift                       ink, paper, a low sun: the look
    Catalog/   SyncEngine, Catalog, SQLite, Query     the replica, and reading a search
               Screenshots, API                       which photos are screenshots; asking the server
    Images/    ImageStore, Downloader                 thumbnails and kept photos
    Library/   LibraryModel, Grid, Viewer, LibraryView, SearchView, FilterSheet
               Movie                                  a video, and a Live Photo's clip, in the viewer
               Albums                                 the Albums tab (chapter 26)
               LocalPhotos, OnPhone                   the phone's own photos, in the Library and the viewer
               Private                                the viewer's private mark; withdraw and release
    ThisPhoneView, UploadsView, ForegroundUploader    what the phone keeps, and sending
    WebView                                           a server page inside the app (an album's review)
```

| Area | Files | Swift lines (code) |
|---|---|---:|
| Catalog (replica, SQL wrapper, query reading, screenshots, server API) | 6 | 985 |
| Images (thumbnail store, downloader) | 2 | 306 |
| Library (grid, viewer, videos, Library and Search tabs, albums, filters, the phone's own photos, the private mark) | 11 | 4,066 |
| Uploads and the phone gate (extension, request, gate, foreground uploader, status, view, the Inbox) | 8 | 1,082 |
| App shell, design, This iPhone, web view, server address | 6 | 249 |
| **Total** | **33** | **6,688** |

Measured with `tokei` on 2026-11-22 (multiplayer phase 6 added the phone gate and the Inbox: 954 lines);
the gate's unit tests (`ios/Tests/`) are 170 more. When this chapter was first written (2026-11-14) the app was 23 files
and 3,481 lines; the Albums tab, the phone's own photos in the Library, best first, stacks,
favourites, and videos and Live Photos came after.

Its server-side counterparts are small: [sync.py](../../photo-estate/sync.py) (98 lines of code),
[upload.py](../../photo-estate/upload.py) (340), and a few dozen lines in `embed.py` and `photo_app.py`.

Two decisions about the code itself:

- **No third-party packages.** SQLite is the system library (`import SQLite3`), the network is
  `URLSession`, the JSON is `JSONSerialization`. A small wrapper, `SQLite.swift` (146 lines), gives
  prepared statements (up to 64 kept for reuse) and a `Store` that pairs one writing and one reading
  connection, each on its own queue (WAL lets them overlap), so nothing touches the database on the
  main thread. The app has nothing to update but itself.
- **SwiftUI for screens, UIKit for the two things that must be fast.** The grid is a
  `UICollectionView` and the viewer's pager and zoom are a `UIPageViewController` with `UIScrollView`s
  (chapter 23). Everything else (filters, settings, the search page) is SwiftUI.

## Where the server's address comes from

There is no login and no server-picker screen. The address is a build setting,
`SERVER_BASE` in `project.yml`, copied into the app's `Info.plist` as `BackgroundUploadURLBase` and read
back by `Server.baseURL`. The upload extension reads the same key, which is why it lives in `Shared/`.
For the Simulator against a local server (the iOS 27 Simulator runs the real project, `project.yml`, too; only
the background upload extension does not run there):

```bash
cd photo-estate && uv run --locked embed.py serve --demo --port 8791          # the 104-photo demo library
cd ios && xcodegen -s project-sim.yml && xcodebuild -project PhotoEstateSim.xcodeproj \
    -scheme PhotoEstate -sdk iphonesimulator -derivedDataPath build SERVER_BASE=http://127.0.0.1:8791 build
```

**Who the phone is.** The phone sends no login: through `tailscale serve` the login comes with every request,
and the server maps it to a member (chapter 11); the app asks `GET /api/me` and shows the answer in the Inbox
and on Uploads. A demo server (`--demo`) takes the member from an `X-Demo-Member` header or a `demo_member`
cookie instead, so a **debug build started with `-demoMember <name>`** (`xcrun simctl launch <device>
com.jflam.photoestate -demoMember ben`) sets that cookie, for that launch only, on every request and in the web
views (`Server.demoCookie`). A server without `--demo` ignores it; a release build has none.

Because the web app has no authentication of its own (chapter 16), the app inherits the same rule:
**the network is the access control.** The phone reaches the server only over the tailnet, and
`NSAllowsLocalNetworking` permits plain HTTP only to local addresses for the Simulator.

## Starting up

`ContentView` is four tabs (Library, Albums, Inbox, Search). Every time the app becomes active it does these
things in order:

1. `ImageStore.retryNetwork()`: forget that the server was unreachable a moment ago.
2. `SyncEngine.sync()`: ask the server what changed (chapter 20).
3. `Downloader.restart()`: fetch whatever the phone should hold but doesn't yet (chapter 22).
4. `GateModel.refresh()`: who this phone's member is and their upload policy (`/api/me`), their opt-outs
   (`/api/tombstones`), their inbox on the server (`/api/inbox`); new photos the extension recorded become a
   batch to look over, and what was approved is sent (chapter 24).

**The Inbox tab** carries a badge: the phone's own batches waiting to be looked over plus the server's open items.
One list: *On this iPhone* (the batches, made on the phone: the server does not know the photos exist until they
are shared), *From your library* (the server's items, each opening the page that decides it in the same web view
as People, whose own tab bar is hidden there by a script the web view adds; a notice, a lens that changed, is put
away when opened, as on the web), *Older photos* a chunk at a time, and *Kept back on this iPhone*. Chapter 24 has
the gate itself.

**A question** opens natively (`QuestionsView.swift`): the item's questions from `GET /api/questions`, each with
who asks, why and its photos (a tap shows one bigger), and a teller (`Teller.swift`): a field, *Record*, *I don’t
know*, *Send answer*. The microphone is asked for (and the system's prompt shown, with its usage string) only when
Record is pressed. `AVAudioRecorder` records AAC, mono, 64 kbit/s, into an `.m4a` in the app's temporary folder,
started off the main thread; the clip can be played, redone or thrown away, and is sent as the request's whole body,
`audio/mp4`. An answered question shows the story under it, asking again every few seconds until the transcript is
written. **The viewer's details** list the photo's stories (who, when, the words or the transcript, *Play the
recording*: fetched from the server and played from memory) and one quiet row, *Tell a story*, which opens the same
teller. What can be checked without a device (reading questions and stories, the words, the teller's table, the
requests) is plain Swift in `StoryModel.swift`, checked by `ios/Tests/run.sh`.

Until the first sync has returned anything, the Library shows a welcome screen. After that it never
waits for the network again: every screen reads the phone's own files, and anything the server adds
arrives as a revision counter going up, which the visible screens notice and redraw on.

## What works with no network

| | Online | Offline |
|---|---|---|
| Browse the library, scroll, the date scrubber | yes | yes |
| Filters (Where, People, Albums, Trips, When, Camera, Favourites, Videos) and their live counts | yes | yes |
| Names and places in a search ("ben san diego"), typed filters (`place:denmark`) | yes | yes |
| A thumbnail of any photo | yes | yes (every one is kept) |
| A full-screen photo | yes | if kept (favourites, recent, or anything you opened) |
| Details: date, place, camera, event, trip, albums, people | yes | yes |
| Describe a photo ("dog in the snow"), **More like this** | yes | **no**: falls back to matching words, and says so |
| Share the original file | yes | shares the best copy it has; a video, nothing (it says so) |
| Play a video, or a Live Photo's clip | yes, streamed from `/video/<sha>` | **no**: its poster, and a line saying the server isn't reachable. A video still on the phone plays from Photos |
| Upload new photos | yes | queued by iOS, sent when the server is reachable |

The one thing that cannot move to the phone is ranking by what a photo *looks like*. That needs the
image model and a vector for every photo (about 3 KB each: 300 MB at 100,000 photos), and a text
encoder model. It is the natural next step (chapter 18) and, for now, the
single reason the app still asks the server a question. Chapter 21 says exactly how the fallback
behaves.

## On a folding iPhone, and an iPad

An iPhone Duo is two phones: narrow when folded, nearly square when open. The app asks one question, whether
the horizontal size class is regular (the open Duo, an iPad), and uses the room for a second pane. From iOS
27.1 that is the system's `ArrangementView` in its `.split` style, which puts the panes side by side with the
phone on its side and one above the other with it upright, and keeps both clear of the fold. Before 27.1 it is
an `HStack`.

| Screen | Folded | Open |
|---|---|---|
| Library, albums, search | Its own row height, kept as `view.rowHeight.compact` | A larger one, kept as `view.rowHeight.regular`: a pinch on one screen leaves the other alone |
| A photo | Details, stories and the map open as sheets | They stay in a pane beside the photo, and so does another shot of its stack, to compare |
| Telling an album's story | The photo over a strip of small ones | The photo beside a grid of all of them |
| Playing an album's story | Three lines of the words | The whole text |
| Looking over a batch, answering a question | A photo opens over the list | It shows beside the list |

**Half folded, standing on a table**, the photo takes the upper half and the buttons lie flat on the lower one.
Only the hinge says so (`onHingeChange`, `partiallyOpen`). Two panes one above the other do not: that is also
how an open phone looks when it is held upright, and then the lower pane has room for the grid.

Opening the phone changes the width of every row. Above 2,000 photos the grid works out its new rows off the
main thread and shows them when they are ready.

## Where to look in the code

| Topic | File |
|---|---|
| The app's four tabs and what happens on launch | [ContentView.swift](../../ios/PhotoEstate/ContentView.swift) |
| The Inbox, who I am, the phone gate | [Gate/](../../ios/PhotoEstate/Gate/), [Shared/PhoneGate.swift](../../ios/Shared/PhoneGate.swift) (chapter 24) |
| Questions answered, stories told and played | [QuestionsView.swift](../../ios/PhotoEstate/Gate/QuestionsView.swift), [Teller.swift](../../ios/PhotoEstate/Gate/Teller.swift), [StoryModel.swift](../../ios/PhotoEstate/Gate/StoryModel.swift); the viewer's `StoriesSection` in [Viewer.swift](../../ios/PhotoEstate/Library/Viewer.swift) |
| The viewer's private mark, withdraw and release | [Library/Private.swift](../../ios/PhotoEstate/Library/Private.swift) |
| The server address | [Shared/Server.swift](../../ios/Shared/Server.swift) |
| The project definitions | [project.yml](../../ios/project.yml), [project-sim.yml](../../ios/project-sim.yml) |
| The SQLite wrapper | [Catalog/SQLite.swift](../../ios/PhotoEstate/Catalog/SQLite.swift) |
| Videos and Live Photos in the viewer | [Library/Movie.swift](../../ios/PhotoEstate/Library/Movie.swift), [Library/Viewer.swift](../../ios/PhotoEstate/Library/Viewer.swift) |
| The server's side | [sync.py](../../photo-estate/sync.py), [upload.py](../../photo-estate/upload.py) |
