import SwiftUI

@MainActor final class Monitor: ObservableObject {
    @Published private(set) var system = SystemMemory.read()
    @Published private(set) var load = 0.0
    @Published private(set) var apps: [AppUsage] = []
    private let scanner = AppScanner()
    private var processor = ProcessorLoad()
    private let sensors = Sensors()
    @Published private(set) var power = PowerStatus()
    let hibernator = Hibernator()
    let lid = LidKeeper()

    init() {
        // Wake paused apps and give back the lid setting on the way out, including when asked to stop.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [hibernator, lid] _ in
            MainActor.assumeIsolated {
                hibernator.wakeAll()
                lid.release()
            }
        }
        Task { [weak self] in
            while let self {
                await self.refresh()
                // The first reading has nothing to compare with, so take the second one soon after.
                try? await Task.sleep(for: .seconds(self.hasCompared ? 5 : 1))
                self.hasCompared = true
            }
        }
    }

    private var hasCompared = false

    func refresh() async {
        let reading = await scanner.scan(running: NSWorkspace.shared.runningApplications, tools: lid.tools)
        apps = reading.apps
        system = SystemMemory.read()
        load = processor.read()
        power = sensors.read()
        lid.update(apps: apps, tools: reading.tools, power: power)
    }
}

/// Usage Monitor lives in the menu bar, so closing its window leaves it running.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var stopSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        stopSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        stopSignal?.setEventHandler { NSApp.terminate(nil) }
        stopSignal?.resume()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct UsageMonitorApp: App {
    @StateObject private var monitor = Monitor()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Usage Monitor", id: "main") { ContentView(monitor: monitor) }
            .defaultSize(width: 440, height: 720)
            // ⌘Q only closes the window. Quitting is done from the menu bar.
            .commands {
                CommandGroup(replacing: .appTermination) {
                    Button("Close Window") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("q")
                }
            }
        MenuBarExtra {
            MenuBarPanel(monitor: monitor)
        } label: {
            MenuBarLabel(system: monitor.system, power: monitor.power)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(monitor: monitor, lid: monitor.lid) }
    }
}

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case percent = "Percentage left", amount = "Amount left", icon = "Icon only"
    var id: String { rawValue }
}

extension SystemMemory {
    /// Green with plenty left, orange when it's getting low, red when it's nearly gone.
    var color: NSColor { percentLeft >= 25 ? .systemGreen : percentLeft >= 10 ? .systemOrange : .systemRed }
}

/// The menu bar strips colour from text, so the coloured figure is drawn as a picture.
struct MenuBarLabel: View {
    let system: SystemMemory
    let power: PowerStatus
    @AppStorage("menuBarStyle") private var style = MenuBarStyle.percent
    @AppStorage("menuBarBattery") private var showsBattery = true

    private var text: String? {
        switch style {
        case .percent: "\(system.percentLeft)%"
        case .amount: formatBytes(system.available)
        case .icon: nil
        }
    }

    /// Time to empty, or to full while charging, as hours:minutes. Nothing to show when just plugged in.
    private var batteryText: String? {
        guard showsBattery, let charge = power.charge, !power.pluggedIn || power.charging else { return nil }
        guard let minutes = power.minutesLeft else { return "\(charge)%" }
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    var body: some View {
        Image(nsImage: picture).accessibilityLabel(
            "\(system.percentLeft)% of RAM left" + (batteryText.map { ", \(power.timeTitle) \($0)" } ?? ""))
    }

    private var picture: NSImage {
        var parts = [part("memorychip", text, system.color)]
        if let batteryText {
            let low = !power.charging && (power.charge ?? 100) <= 20
            parts.append(part(power.charging ? "battery.100percent.bolt" : "battery.75percent", batteryText,
                              low ? .systemRed : .labelColor))
        }
        let spacing: CGFloat = 9
        let width = parts.map(\.size.width).reduce(0, +) + spacing * CGFloat(parts.count - 1)
        let image = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
            var x: CGFloat = 0
            for part in parts {
                part.draw(in: NSRect(x: x, y: 0, width: part.size.width, height: part.size.height))
                x += part.size.width + spacing
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// A symbol with its figure beside it.
    private func part(_ name: String, _ text: String?, _ color: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [color]))
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) ?? NSImage()
        let label = NSAttributedString(string: text ?? "", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: color])
        let gap: CGFloat = text == nil ? 0 : 4
        let size = NSSize(width: ceil(symbol.size.width + gap + label.size().width), height: 18)
        return NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(x: 0, y: (size.height - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height))
            label.draw(at: NSPoint(x: symbol.size.width + gap, y: (size.height - label.size().height) / 2))
            return true
        }
    }
}

/// What drops down from the menu bar: the same summary and the biggest apps.
struct MenuBarPanel: View {
    @ObservedObject var monitor: Monitor
    @AppStorage("metric") private var chosen = Metric.memory
    @AppStorage("hiddenMetrics") private var hidden = ""
    private var metric: Metric { Metric.visible(hidden: hidden, chosen: chosen) }
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetricPicker(chosen: $chosen, metric: metric, hidden: hidden)
            SummaryView(monitor: monitor, metric: metric)
            Divider()
            ForEach(metric.sort(monitor.apps).filter { !$0.isBackground }.prefix(metric == .energy ? 3 : 6)) { AppRow(app: $0, metric: metric, hibernator: monitor.hibernator) }
            HibernatedList(apps: monitor.apps, hibernator: monitor.hibernator)
            Divider()
            LidRow(lid: monitor.lid)
            Divider()
            HStack {
                Button("Show All Apps") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                SettingsButton()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 360)
    }
}

struct ContentView: View {
    @ObservedObject var monitor: Monitor
    @AppStorage("metric") private var chosen = Metric.memory
    @AppStorage("hiddenMetrics") private var hidden = ""
    private var metric: Metric { Metric.visible(hidden: hidden, chosen: chosen) }
    @State private var selection = Set<String>()
    @State private var confirmingQuit = false
    @State private var forcing: AppUsage?     // waiting for the user to confirm
    @State private var problem: String?

    private var chosenApps: [AppUsage] { monitor.apps.filter { selection.contains($0.id) } }
    private var selected: AppUsage? { chosenApps.count == 1 ? chosenApps.first : nil }

    /// Any app in the list except this one. Background processes are never offered.
    private func canForceQuit(_ app: AppUsage?) -> Bool {
        guard let app else { return false }
        return !app.isBackground && app.pid != getpid() && !app.processes.isEmpty
    }

    private func forceQuit(_ app: AppUsage) {
        // Use the latest list of its processes, in case it changed while the question was open.
        monitor.hibernator.wake(app.id)
        let processes = monitor.apps.first { $0.id == app.id }?.processes ?? []
        Task {
            let outcome = await Task.detached { ForceQuit.run(processes) }.value
            if case .failed = outcome { problem = "Part of \(app.name) couldn't be stopped." }
            await monitor.refresh()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                MetricPicker(chosen: $chosen, metric: metric, hidden: hidden)
                SummaryView(monitor: monitor, metric: metric)
            }
            .padding(16)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            List(metric.sort(monitor.apps), selection: $selection) { app in
                AppRow(app: app, metric: metric, hibernator: monitor.hibernator)
                    .contextMenu {
                        if monitor.hibernator.isPaused(app.id) {
                            Button("Wake \(app.name)") { monitor.hibernator.wake(app.id) }
                        } else {
                            Button("Hibernate \(app.name)") { monitor.hibernator.hibernate(app) }
                                .disabled(!monitor.hibernator.canHibernate(app))
                        }
                        Button("Force Quit \(app.name)…") { forcing = app }.disabled(!canForceQuit(app))
                    }
            }
                .overlay { if monitor.apps.isEmpty { ProgressView() } }
            Divider()
            LidRow(lid: monitor.lid).padding(.horizontal, 12).padding(.top, 10)
            Text(metric.footnote).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 8)
            HStack {
                SettingsButton()
                Spacer()
                HibernateButtons(apps: chosenApps, hibernator: monitor.hibernator)
                Button("Quit App…") { confirmingQuit = true }
                    .disabled(selected?.pid == nil)
                Button("Force Quit…") { forcing = selected }
                    .disabled(!canForceQuit(selected))
            }
            .padding(12)
        }
        .frame(minWidth: 420, minHeight: 660)
        .confirmationDialog("Force quit \(forcing?.name ?? "this app")?",
                            isPresented: Binding(get: { forcing != nil }, set: { if !$0 { forcing = nil } }),
                            presenting: forcing) { app in
            Button("Force Quit", role: .destructive) { forceQuit(app) }
        } message: { _ in
            Text("It stops immediately, along with its helper processes, and unsaved work is lost.")
        }
        .alert("Couldn't force quit", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
        .confirmationDialog("Quit \(selected?.name ?? "this app")?", isPresented: $confirmingQuit, presenting: selected) { app in
            Button("Quit \(app.name)") {
                monitor.hibernator.wake(app.id)
                if let pid = app.pid { NSRunningApplication(processIdentifier: pid)?.terminate() }
            }
        } message: { _ in
            Text("It closes normally, so it can still ask you to save your work.")
        }
    }
}

struct MetricPicker: View {
    @Binding var chosen: Metric
    let metric: Metric
    let hidden: String

    var body: some View {
        let shown = Metric.shown(hidden: hidden)
        if shown.count > 1 {
            Picker("Show", selection: Binding(get: { metric }, set: { chosen = $0 })) {
                ForEach(shown) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}

struct SettingsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        } label: {
            Image(systemName: "gearshape")
        }
        .help("Settings")
        .accessibilityLabel("Settings")
    }
}

struct SummaryView: View {
    @ObservedObject var monitor: Monitor
    let metric: Metric

    private var all: Usage { monitor.apps.reduce(into: Usage()) { $0 += $1.usage } }

    var body: some View {
        let system = monitor.system
        switch metric {
        case .memory:
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(system.percentLeft)% left")
                        .font(.largeTitle.bold()).monospacedDigit()
                        .foregroundStyle(Color(nsColor: system.color))
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(formatBytes(system.available)) available").fontWeight(.medium)
                        Text("\(formatBytes(system.used)) used").foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                }
                bar(Double(system.used) / Double(max(system.total, 1)), Color(nsColor: system.color))
                Text("\(formatBytes(system.total)) of RAM in this Mac" +
                     (system.swap > 0 ? ", plus \(formatBytes(system.swap)) moved to disk (swap)" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .cpu:
            VStack(alignment: .leading, spacing: 10) {
                figures("In use", String(format: "%.0f%%", monitor.load * 100), "Idle", String(format: "%.0f%%", (1 - monitor.load) * 100))
                bar(monitor.load, .accentColor)
            }
        case .energy:
            let power = monitor.power
            VStack(alignment: .leading, spacing: 10) {
                figures(power.timeTitle, power.timeText, "Processor temperature", degrees(power.chipTemperature))
                Text([power.charge.map { "\($0)% charged" },
                      power.wattHoursLeft.map { String(format: "%.0f Wh of energy left", $0) },
                      power.batteryTemperature.map { "Battery \(degrees($0))" }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(power.heat).font(.caption).foregroundStyle(.secondary)
                Divider()
                Grid(alignment: .leading, verticalSpacing: 4) {
                    if let total = power.totalWatts {
                        reading("bolt", "Whole Mac", String(format: "%.1f W", total))
                    }
                    reading("cpu", "Processor, \(String(format: "%.0f%%", monitor.load * 100)) busy",
                            String(format: "%.1f W from apps", all.watts))
                    if let total = power.totalWatts {
                        reading("square.stack.3d.up", "Screen, graphics and the rest",
                                String(format: "about %.1f W", max(total - all.watts, 0)))
                    }
                    reading("sun.max", "Screen brightness", percent(power.screenBrightness))
                    reading("keyboard", "Keyboard light", percent(power.keyboardLight))
                    reading("network", "Network", "↓ \(formatRate(all.netIn))  ↑ \(formatRate(all.netOut))")
                }
                .font(.callout)
            }
        case .network:
            figures("Downloading", formatRate(all.netIn), "Uploading", formatRate(all.netOut))
        }
    }

    private func degrees(_ celsius: Double?) -> String {
        celsius.map { String(format: "%.0f °C", $0) } ?? "Not reported"
    }

    private func percent(_ level: Double?) -> String {
        level.map { String(format: "%.0f%%", $0 * 100) } ?? "Not reported"
    }

    private func reading(_ symbol: String, _ title: String, _ value: String) -> some View {
        GridRow {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
            Text(value).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func bar(_ fraction: Double, _ color: Color) -> some View {
        ProgressView(value: min(max(fraction, 0), 1)).tint(color)
    }

    private func figures(_ left: String, _ leftValue: String, _ right: String, _ rightValue: String) -> some View {
        HStack(alignment: .top) {
            figure(left, leftValue, .leading)
            Spacer()
            figure(right, rightValue, .trailing)
        }
    }

    private func figure(_ title: String, _ value: String, _ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
        }
    }
}

struct AppRow: View {
    let app: AppUsage
    let metric: Metric
    @ObservedObject var hibernator: Hibernator

    private var icon: NSImage {
        if let path = app.bundlePath { return NSWorkspace.shared.icon(forFile: path) }
        return NSImage(systemSymbolName: "gearshape.2", accessibilityDescription: nil) ?? NSImage()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: icon).resizable().scaledToFit().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1)
                if hibernator.isPaused(app.id) {
                    Label("Hibernated", systemImage: "moon.zzz.fill").font(.caption).foregroundStyle(.indigo)
                } else if let detail = metric.detail(app.usage) {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Text(metric.value(app.usage)).monospacedDigit()
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Hibernates the selected apps, or wakes them if they are all hibernated.
struct HibernateButtons: View {
    let apps: [AppUsage]
    @ObservedObject var hibernator: Hibernator

    var body: some View {
        if !apps.isEmpty && apps.allSatisfy({ hibernator.isPaused($0.id) }) {
            Button("Wake") { apps.forEach { hibernator.wake($0.id) } }
        } else {
            Button("Hibernate") { apps.forEach { hibernator.hibernate($0) } }
                .disabled(!apps.contains(where: hibernator.canHibernate))
                .help("Pauses the selected apps without quitting them")
        }
    }
}

/// Wake buttons in the menu bar panel.
struct HibernatedList: View {
    let apps: [AppUsage]
    @ObservedObject var hibernator: Hibernator

    var body: some View {
        ForEach(apps.filter { hibernator.isPaused($0.id) }) { app in
            HStack {
                Label("\(app.name) is hibernated", systemImage: "moon.zzz.fill").font(.callout).lineLimit(1)
                Spacer()
                Button("Wake") { hibernator.wake(app.id) }
            }
        }
    }
}

/// The choice of what closing the lid does.
struct LidRow: View {
    @ObservedObject var lid: LidKeeper

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Lid closed", systemImage: "laptopcomputer").fixedSize()
                Spacer()
                Picker("When the lid closes", selection: $lid.choice) {
                    ForEach(LidChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            Text(lid.status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if lid.choice == .waitForAI && !lid.isSetUp {
                Button("Set Up (asks for your password once)…") { lid.setUp() }
            }
        }
    }
}
