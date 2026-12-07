import BackgroundTasks
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = ThumbPackBackgroundSession.shared
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Downloader.bgTaskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in Downloader.shared.handleBackgroundTask(processing) }
        }
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        ThumbPackBackgroundSession.shared.handleBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
    }
}

@main
struct PhotoEstateApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        LaunchPerf.mark("app.init")
        Server.useDemoMember()
        LaunchHead.start()                  // open SQLite, read top 120 rows, and decode top 36 thumbs off-main during SwiftUI mount
    }       // a debug build pointed at a demo server, as one of its members (Server.swift)

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
