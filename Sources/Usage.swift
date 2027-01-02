import AppKit
import Darwin
import IOKit

struct SystemMemory {
    var total: UInt64 = 0
    var used: UInt64 = 0
    var swap: UInt64 = 0
    var available: UInt64 { total > used ? total - used : 0 }
    var percentLeft: Int { total == 0 ? 0 : Int((Double(available) / Double(total) * 100).rounded()) }

    /// "Used" is counted the way Activity Monitor does: app memory + wired + compressed.
    /// Cached files are left out because macOS gives that space back when apps need it.
    static func read() -> SystemMemory {
        var result = SystemMemory(total: ProcessInfo.processInfo.physicalMemory)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            let app = UInt64(stats.internal_page_count) - min(UInt64(stats.purgeable_count), UInt64(stats.internal_page_count))
            let pages = app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
            result.used = min(pages * UInt64(getpagesize()), result.total)
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { result.swap = swap.xsu_used }
        return result
    }
}

/// What one process, or one app once its processes are added up, is using.
struct Usage {
    var footprint: UInt64 = 0    // what Activity Monitor shows as memory
    var model: UInt64 = 0        // AI model files held in RAM, which Activity Monitor leaves out
    var unmeasuredModel = false
    var cpu: Double = 0          // 1.0 is one processor core kept fully busy
    var watts: Double = 0        // processor power
    var gpu: Double = 0          // share of the graphics chip's time
    var netIn: Double = 0        // bytes a second
    var netOut: Double = 0
    var totalIn: UInt64 = 0      // bytes since Usage Monitor opened
    var totalOut: UInt64 = 0
    var memory: UInt64 { footprint + model }
    var network: Double { netIn + netOut }

    static func += (left: inout Usage, right: Usage) {
        left.footprint += right.footprint
        left.model += right.model
        left.unmeasuredModel = left.unmeasuredModel || right.unmeasuredModel
        left.cpu += right.cpu
        left.watts += right.watts
        left.gpu += right.gpu
        left.netIn += right.netIn
        left.netOut += right.netOut
        left.totalIn += right.totalIn
        left.totalOut += right.totalOut
    }
}

struct AppUsage: Identifiable {
    let id: String
    let name: String
    let bundlePath: String?
    let pid: pid_t?              // set only when the app can be asked to quit
    var usage = Usage()
    var processes: [pid_t] = []  // everything counted under this app
    var isBackground: Bool { id == "background" }
}

/// Adds up every process under the app it works for. CPU, energy and graphics are measured
/// between one scan and the next, so they read zero the first time.
actor AppScanner {
    private struct Sample {
        var cpuTime: UInt64      // nanoseconds
        var energy: UInt64       // nanojoules
        var gpuTime: UInt64      // nanoseconds
    }

    private let network = NetworkMonitor()
    private var previous: [pid_t: Sample] = [:]
    private var previousTime = DispatchTime.now().uptimeNanoseconds
    private var modelsByPID: [pid_t: Set<String>] = [:]
    private var modelsCheckedAt = Date.distantPast

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
    /// macOS's own record of which app a helper process works for (Safari's tabs, for example).
    private static let responsiblePID: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    // Only touched by scan, which never runs twice at once.
    nonisolated(unsafe) private static var modelsByPID: [pid_t: Set<String>] = [:]
    nonisolated(unsafe) private static var modelsCheckedAt = Date.distantPast

    /// `tools` are command line programs to add up on their own, wherever they run from.
    func scan(running: [NSRunningApplication], tools: Set<String> = []) -> (apps: [AppUsage], tools: [String: Usage]) {
        var toolUsage: [String: Usage] = [:]
        var apps: [pid_t: AppUsage] = [:]
        for app in running {
            guard let url = app.bundleURL, url.pathExtension == "app", !app.isTerminated else { continue }
            guard app.activationPolicy != .prohibited else { continue }
            // Dock, Control Centre and the like belong with the background processes, as does an app inside another app.
            let inSystem = url.path.hasPrefix("/System/Library/") && app.bundleIdentifier != "com.apple.finder"
            if inSystem || url.deletingLastPathComponent().path.contains(".app/") { continue }
            let pid = app.processIdentifier
            apps[pid] = AppUsage(id: "\(pid)", name: Self.displayName(app, url), bundlePath: url.path, pid: pid)
        }
        let lmStudio = apps.values.first { $0.name == "LM Studio" }?.pid

        let pids = Self.allPIDs()
        var parents: [pid_t: pid_t] = [:]
        for pid in pids { parents[pid] = Self.parent(of: pid) }

        // Looking inside processes for model files is the slow part, so do it less often and
        // skip small ones. Anything running a model uses far more than 50 MB besides the file.
        if Date().timeIntervalSince(modelsCheckedAt) > 15 {
            modelsByPID = [:]
            for pid in pids where (Self.resources(of: pid)?.ri_phys_footprint ?? 0) > 50 << 20 {
                let files = Self.modelFiles(mappedBy: pid)
                if !files.isEmpty { modelsByPID[pid] = files }
            }
            modelsCheckedAt = Date()
        }

        var background = AppUsage(id: "background", name: "Background and system helpers", bundlePath: nil, pid: nil)
        var headless = AppUsage(id: "lmstudio", name: "LM Studio (background)", bundlePath: nil, pid: nil)
        var countedModels = Set<String>()
        var samples: [pid_t: Sample] = [:]
        let gpuTimes = Self.gpuTimes()
        let traffic = network.latest()
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(max(now - previousTime, 1))

        for pid in Set(pids).union(traffic.keys) {
            var usage = Usage()
            if let flow = traffic[pid] {
                usage.netIn = flow.rateIn
                usage.netOut = flow.rateOut
                usage.totalIn = flow.totalIn
                usage.totalOut = flow.totalOut
            }
            if let info = Self.resources(of: pid) {   // nil for other users' and system processes
                usage.footprint = info.ri_phys_footprint
                let sample = Sample(cpuTime: Self.nanoseconds(info.ri_user_time + info.ri_system_time),
                                    energy: info.ri_energy_nj, gpuTime: gpuTimes[pid] ?? 0)
                samples[pid] = sample
                if let old = previous[pid] {
                    func rate(_ new: UInt64, _ old: UInt64) -> Double { new > old ? Double(new - old) / elapsed : 0 }
                    usage.cpu = rate(sample.cpuTime, old.cpuTime)
                    usage.watts = rate(sample.energy, old.energy)   // nanojoules per nanosecond
                    usage.gpu = rate(sample.gpuTime, old.gpuTime)
                }
                for path in modelsByPID[pid] ?? [] where countedModels.insert(path).inserted {
                    if let resident = Self.residentBytes(ofFile: path) { usage.model += resident } else { usage.unmeasuredModel = true }
                }
            }
            if !tools.isEmpty, let tool = Self.tool(of: pid, tools: tools, parents: parents) { toolUsage[tool, default: Usage()] += usage }
            if let owner = Self.owner(of: pid, apps: apps, parents: parents) {
                apps[owner]!.usage += usage
                apps[owner]!.processes.append(pid)
            } else if Self.path(of: pid).contains("/.lmstudio/") {
                if let lmStudio {
                    apps[lmStudio]!.usage += usage
                    apps[lmStudio]!.processes.append(pid)
                } else {
                    headless.usage += usage
                    headless.processes.append(pid)
                }
            } else {
                background.usage += usage
            }
        }
        previous = samples
        previousTime = now
        return ((Array(apps.values) + [headless, background]).filter { $0.usage.memory > 0 }, toolUsage)
    }

    /// The tool a process is, or was started by, so that a build an assistant runs counts as its work.
    private static func tool(of pid: pid_t, tools: Set<String>, parents: [pid_t: pid_t]) -> String? {
        var current = pid
        for _ in 0..<32 {
            let parts = path(of: current).split(separator: "/").map(String.init)
            if let match = tools.first(where: { tool in parts.contains(tool) || parts.last?.hasPrefix(tool + "-") == true }) { return match }
            guard let next = parents[current], next > 1, next != current else { return nil }
            current = next
        }
        return nil
    }

    /// Some apps report a blank or invisible name, so fall back to the app's file name.
    private static func displayName(_ app: NSRunningApplication, _ url: URL) -> String {
        let name = app.localizedName ?? ""
        let visible = name.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return visible ? name : url.deletingPathExtension().lastPathComponent
    }

    private static func owner(of pid: pid_t, apps: [pid_t: AppUsage], parents: [pid_t: pid_t]) -> pid_t? {
        if apps[pid] != nil { return pid }
        if let responsible = responsiblePID?(pid), apps[responsible] != nil { return responsible }
        var current = pid
        for _ in 0..<32 {
            guard let next = parents[current], next > 1, next != current else { return nil }
            if apps[next] != nil { return next }
            current = next
        }
        return nil
    }

    private static func allPIDs() -> [pid_t] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let found = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(found))).filter { $0 > 0 }
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbsi_ppid)
    }

    private static func path(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, 4096) > 0 ? String(cString: buffer) : ""
    }

    private static func resources(of pid: pid_t) -> rusage_info_v6? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return status == 0 ? info : nil
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        ticks / UInt64(timebase.denom) * UInt64(timebase.numer)
    }

    /// Time each process has spent on the graphics chip, as reported by Apple's graphics driver.
    /// Intel Macs don't report this.
    private static func gpuTimes() -> [pid_t: UInt64] {
        var times: [pid_t: UInt64] = [:]
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else { return times }
        defer { IOObjectRelease(accelerators) }
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }
            while case let client = IOIteratorNext(clients), client != 0 {
                defer { IOObjectRelease(client) }
                func property(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(client, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                guard let usage = property("AppUsage") as? [[String: Any]], !usage.isEmpty,
                      let creator = property("IOUserClientCreator") as? String,   // "pid 123, Name"
                      let pid = pid_t(creator.dropFirst(4).prefix { $0.isNumber }) else { continue }
                for entry in usage { times[pid, default: 0] += (entry["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0 }
            }
        }
        return times
    }

    // MARK: AI model files

    /// llama.cpp maps a model file straight into memory. macOS doesn't charge those pages to the
    /// process, so Activity Monitor's per-app figure misses them. Only model files are looked at.
    private static func modelFiles(mappedBy pid: pid_t) -> Set<String> {
        let onlyMappedFiles: Int32 = 22   // PROC_PIDREGIONPATHINFO2
        var files = Set<String>()
        var address: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        for _ in 0..<20_000 {
            var region = proc_regionwithpathinfo()
            guard proc_pidinfo(pid, onlyMappedFiles, address, &region, size) == size else { break }
            let next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
            guard region.prp_prinfo.pri_size >= 16 << 20 else { continue }
            let path = withUnsafeBytes(of: region.prp_vip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if isModel(path) { files.insert(path) }
        }
        return files
    }

    private static func isModel(_ path: String) -> Bool {
        let lower = path.lowercased()
        return [".gguf", ".ggml", ".safetensors"].contains { lower.hasSuffix($0) } || lower.contains("/.ollama/models/blobs/")
    }

    /// How much of a file is in RAM right now. Mapping it here reads nothing from disk.
    private static func residentBytes(ofFile path: String) -> UInt64? {
        let file = open(path, O_RDONLY)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_size > 0 else { return nil }
        let length = Int(info.st_size)
        guard let base = mmap(nil, length, PROT_READ, MAP_SHARED, file, 0), base != MAP_FAILED else { return nil }
        defer { munmap(base, length) }
        let page = Int(getpagesize())
        var pages = [CChar](repeating: 0, count: (length + page - 1) / page)
        guard mincore(base, length, &pages) == 0 else { return nil }
        return UInt64(pages.reduce(0) { $0 + ($1 & CChar(MINCORE_INCORE) != 0 ? 1 : 0) }) * UInt64(page)
    }
}

/// Share of all processor cores in use, between one reading and the next.
struct ProcessorLoad {
    private var previous: (busy: UInt64, total: UInt64)?

    mutating func read() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        let ticks = info.cpu_ticks   // user, system, idle, nice
        let busy = UInt64(ticks.0) + UInt64(ticks.1) + UInt64(ticks.3)
        let total = busy + UInt64(ticks.2)
        defer { previous = (busy, total) }
        guard let previous, total > previous.total, busy >= previous.busy else { return 0 }
        return Double(busy - previous.busy) / Double(total - previous.total)
    }
}

func formatBytes(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
    return mb >= 1 || bytes == 0 ? String(format: "%.0f MB", mb) : String(format: "%.0f KB", mb * 1024)
}
