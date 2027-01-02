import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var lid: LidKeeper
    @AppStorage("hiddenMetrics") private var hidden = ""
    @AppStorage("menuBarStyle") private var style = MenuBarStyle.percent
    @AppStorage("menuBarBattery") private var showsBattery = true
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem: String?

    var body: some View {
        Form {
            Section("Show") {
                let shown = Metric.shown(hidden: hidden)
                ForEach(Metric.allCases) { metric in
                    Toggle(isOn: Binding(get: { shown.contains(metric) }, set: { set(metric, shown: $0) })) {
                        Label(metric.title, systemImage: metric.symbol)
                    }
                    .disabled(shown == [metric])   // always keep one
                }
            }
            Section("Menu bar") {
                Picker("RAM left", selection: $style) {
                    ForEach(MenuBarStyle.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Battery time left", isOn: $showsBattery)
            }
            Section("Stay awake while these are working") {
                Menu(lid.apps.isEmpty ? "Choose apps" : lid.apps.sorted().joined(separator: ", ")) {
                    ForEach(Set(monitor.apps.filter { !$0.isBackground }.map(\.name)).union(lid.apps).sorted(), id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { lid.apps.contains(name) },
                                                   set: { if $0 { lid.apps.insert(name) } else { lid.apps.remove(name) } }))
                    }
                }
                TextField("Terminal tools", text: $lid.toolList, prompt: Text("names, with commas"))
                if lid.isSetUp { Button("Remove Lid Setup…") { lid.remove() } }
            }
            Section {
                Toggle("Open when I log in", isOn: Binding(get: { opensAtLogin }, set: setLogin))
                if let loginProblem { Text(loginProblem).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func set(_ metric: Metric, shown: Bool) {
        var visible = Metric.shown(hidden: hidden)
        if shown { visible.append(metric) } else { visible.removeAll { $0 == metric } }
        hidden = Metric.allCases.filter { !visible.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginProblem = nil
        } catch {
            loginProblem = "macOS didn't allow this. Move Usage Monitor to Applications and try again."
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

private extension Metric {
    var title: String {
        switch self {
        case .memory: "RAM"
        case .cpu: "CPU (processor)"
        case .energy: "Energy"
        case .network: "Network"
        }
    }

    var symbol: String {
        switch self {
        case .memory: "memorychip"
        case .cpu: "cpu"
        case .energy: "bolt"
        case .network: "network"
        }
    }
}
