import SwiftUI

@main
struct PhotoEstateApp: App {
    init() {
        LaunchPerf.mark("app.init")
        Server.useDemoMember()
        LaunchHead.start()                  // open SQLite, read top 120 rows, and decode top 36 thumbs off-main during SwiftUI mount
    }       // a debug build pointed at a demo server, as one of its members (Server.swift)

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
