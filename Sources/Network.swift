import Foundation

/// Per-process network traffic to and from other devices, read from nettop, the network tool that comes with macOS.
/// nettop is run once for each reading: left running with its output captured, it keeps a processor core busy.
final class NetworkMonitor: @unchecked Sendable {
    struct Flow {
        var rateIn: Double = 0
        var rateOut: Double = 0
        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0
    }

    private typealias Counters = [pid_t: (bytesIn: UInt64, bytesOut: UInt64)]
    private let lock = NSLock()
    private var flows: [pid_t: Flow] = [:]
    // Only touched by the reading loop.
    private var counters: Counters?
    private var readAt = DispatchTime.now()
    private var loop: Task<Void, Never>?

    init() {
        loop = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.update(Self.readCounters())
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    deinit { loop?.cancel() }

    func latest() -> [pid_t: Flow] {
        lock.withLock { flows }
    }

    private static func readCounters() -> Counters {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-P", "-x", "-t", "external", "-L", "1", "-J", "bytes_in,bytes_out"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var counters: Counters = [:]
        // One "name.pid,in,out," line for each process, after a heading line.
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { continue }
            let name = fields[fields.count - 4]
            guard let dot = name.lastIndex(of: "."), let pid = pid_t(name[name.index(after: dot)...]),
                  let bytesIn = UInt64(fields[fields.count - 3]), let bytesOut = UInt64(fields[fields.count - 2]) else { continue }
            counters[pid] = (bytesIn, bytesOut)
        }
        return counters
    }

    private func update(_ latest: Counters) {
        guard !latest.isEmpty else { return }
        let now = DispatchTime.now()
        let seconds = Double(now.uptimeNanoseconds - readAt.uptimeNanoseconds) / 1e9
        let earlier = counters
        counters = latest
        readAt = now
        // The first reading is traffic from before Usage Monitor opened.
        guard let earlier, seconds > 0 else { return }
        lock.withLock {
            var updated: [pid_t: Flow] = [:]
            for (pid, count) in latest {
                var flow = flows[pid] ?? Flow()
                // A process that appears later is all new. A count drops when a connection closes.
                let before = earlier[pid] ?? (0, 0)
                let newIn = count.bytesIn > before.bytesIn ? count.bytesIn - before.bytesIn : 0
                let newOut = count.bytesOut > before.bytesOut ? count.bytesOut - before.bytesOut : 0
                flow.rateIn = Double(newIn) / seconds
                flow.rateOut = Double(newOut) / seconds
                flow.totalIn += newIn
                flow.totalOut += newOut
                updated[pid] = flow
            }
            for (pid, old) in flows where updated[pid] == nil {   // gone quiet: keep its total
                updated[pid] = Flow(totalIn: old.totalIn, totalOut: old.totalOut)
            }
            flows = updated
        }
    }
}
