import Foundation
import QuartzCore

/// Lightweight cold-launch profiler: records wall-clock ms since app start for each milestone
/// into `Library/Application Support/PhotoEstate/launch-perf.txt` so we can measure real-device
/// launch latency directly off the phone (`devicectl device copy from`).
enum LaunchPerf {
    #if DEBUG
    private static let lock = NSLock()
    private static let t0 = CACurrentMediaTime()
    private static var lines: [String] = []
    private static var once: Set<String> = []
    private static var flushScheduled = false

    static func mark(_ label: String, onlyOnce: Bool = false) {
        let ms = (CACurrentMediaTime() - t0) * 1000.0
        let thread = Thread.isMainThread ? "main" : "  bg"
        lock.lock()
        if onlyOnce && once.contains(label) { lock.unlock(); return }
        if onlyOnce { once.insert(label) }
        let line = String(format: "%7.1f ms  [%@]  %@", ms, thread, label)
        lines.append(line)
        let shouldSchedule = !flushScheduled
        if shouldSchedule { flushScheduled = true }
        lock.unlock()
        if shouldSchedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { flush() }
        }
    }

    static func flush() {
        lock.lock()
        flushScheduled = false
        let text = lines.joined(separator: "\n") + "\n"
        lock.unlock()
        let url = Catalog.folder.appendingPathComponent("launch-perf.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
    #else
    @inline(__always) static func mark(_ label: String, onlyOnce: Bool = false) {}
    #endif
}
