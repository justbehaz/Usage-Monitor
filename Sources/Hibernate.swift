import AppKit
import Darwin

/// Hibernating pauses every process of an app without quitting it: it stops using the processor, energy and
/// network, and macOS can move its memory out as other apps need the room. Waking carries on where it was.
@MainActor final class Hibernator: ObservableObject {
    private struct Paused: Codable {
        var bundlePath: String?
        var processes: [Int32: UInt64]   // process number to start time
    }

    /// Kept on disk too, so that apps are woken even if Usage Monitor stopped unexpectedly.
    private var paused: [String: Paused] = [:] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(paused), forKey: "hibernated") }
    }
    private var observer: NSObjectProtocol?

    init() {
        if let data = UserDefaults.standard.data(forKey: "hibernated"),
           let saved = try? JSONDecoder().decode([String: Paused].self, from: data) {
            paused = saved
            wakeAll()
        }
        // Switching to a hibernated app wakes it, so it never just looks frozen.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.wake("\(pid)") }
        }
    }

    func isPaused(_ id: String) -> Bool { paused[id] != nil }

    /// Finder and Usage Monitor itself can't be hibernated, and neither can the background processes.
    func canHibernate(_ app: AppUsage) -> Bool {
        !app.isBackground && app.pid != getpid() && !app.processes.isEmpty && !isPaused(app.id)
            && !(app.bundlePath ?? "").hasSuffix("/CoreServices/Finder.app")
    }

    /// Returns false if no part of the app could be paused.
    @discardableResult
    func hibernate(_ app: AppUsage) -> Bool {
        guard canHibernate(app) else { return false }
        var stopped: [Int32: UInt64] = [:]
        for pid in app.processes where pid > 1 && pid != getpid() {
            if let started = Self.started(pid), kill(pid, SIGSTOP) == 0 { stopped[pid] = started }
        }
        guard !stopped.isEmpty else { return false }
        paused[app.id] = Paused(bundlePath: app.bundlePath, processes: stopped)
        objectWillChange.send()
        return true
    }

    func wake(_ id: String) {
        guard let app = paused[id] else { return }
        // A process number can be reused, so only the same process is continued.
        for (pid, started) in app.processes where Self.started(pid) == started { kill(pid, SIGCONT) }
        paused[id] = nil
        objectWillChange.send()
    }

    func wakeAll() {
        for id in Array(paused.keys) { wake(id) }
    }

    private static func started(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}
