import Foundation

enum Metric: String, CaseIterable, Identifiable {
    case memory = "RAM", cpu = "CPU", energy = "Energy", network = "Network"
    var id: String { rawValue }

    /// Biggest first, with the background processes kept at the end.
    func sort(_ apps: [AppUsage]) -> [AppUsage] {
        apps.sorted {
            if $0.isBackground != $1.isBackground { return $1.isBackground }
            let (a, b) = (amount($0.usage), amount($1.usage))
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a > b
        }
    }

    private func amount(_ usage: Usage) -> Double {
        switch self {
        case .memory: Double(usage.memory)
        case .cpu: usage.cpu
        case .energy: usage.watts
        case .network: usage.network
        }
    }

    func value(_ usage: Usage) -> String {
        switch self {
        case .memory: formatBytes(usage.memory)
        case .cpu: String(format: "%.1f%%", usage.cpu * 100 / Double(ProcessInfo.processInfo.activeProcessorCount))
        case .energy: String(format: "%.2f W", usage.watts)
        case .network: formatRate(usage.network)
        }
    }

    /// A second line under the app's name, when there is something worth adding.
    func detail(_ usage: Usage) -> String? {
        switch self {
        case .memory:
            if usage.model > 0 { return "Includes \(formatBytes(usage.model)) for the loaded AI model" }
            return usage.unmeasuredModel ? "Loaded AI model couldn't be measured" : nil
        case .cpu:
            return nil
        case .energy:
            return usage.gpu >= 0.01 ? String(format: "Also using %.0f%% of the graphics chip", min(usage.gpu, 1) * 100) : nil
        case .network:
            guard usage.totalIn + usage.totalOut > 0 else { return nil }
            return "\(formatBytes(usage.totalIn)) down, \(formatBytes(usage.totalOut)) up since Usage Monitor opened"
        }
    }

    var footnote: String {
        switch self {
        case .memory: "macOS's own system processes aren't listed."
        case .cpu: "Share of this Mac's whole processor."
        case .energy: "Watts cover the processor only, not graphics or the screen."
        case .network: "Traffic to and from other devices."
        }
    }
}

func formatRate(_ bytesPerSecond: Double) -> String {
    let kb = bytesPerSecond / 1024
    return kb >= 1024 ? String(format: "%.1f MB/s", kb / 1024) : String(format: "%.0f KB/s", kb)
}

/// Views switched off in Settings are stored as a comma-separated list.
extension Metric {
    static func shown(hidden: String) -> [Metric] {
        let names = hidden.split(separator: ",").map(String.init)
        let shown = allCases.filter { !names.contains($0.rawValue) }
        return shown.isEmpty ? [.memory] : shown
    }

    static func visible(hidden: String, chosen: Metric) -> Metric {
        let shown = shown(hidden: hidden)
        return shown.contains(chosen) ? chosen : shown[0]
    }
}
