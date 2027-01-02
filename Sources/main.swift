import AppKit

// "--print" writes one reading to the terminal instead of opening the app, for checking the numbers.
if CommandLine.arguments.contains("--print") {
    let scanner = AppScanner()
    var load = ProcessorLoad()
    _ = load.read()
    _ = await scanner.scan(running: NSWorkspace.shared.runningApplications)
    try? await Task.sleep(for: .seconds(17))
    let apps = await scanner.scan(running: NSWorkspace.shared.runningApplications).apps
    let system = SystemMemory.read()
    print("used \(formatBytes(system.used)), available \(formatBytes(system.available)), swap \(formatBytes(system.swap)), cpu \(Int(load.read() * 100))%")
    let power = Sensors().read()
    print("\(power.timeTitle): \(power.timeText), charge \(power.charge ?? -1)%, chip \(power.chipTemperature ?? -1), battery \(power.batteryTemperature ?? -1), \(power.heat), \(power.wattHoursLeft ?? -1) Wh, total \(power.totalWatts ?? -1) W, screen \(power.screenBrightness ?? -1), keys \(power.keyboardLight ?? -1)")
    for metric in Metric.allCases {
        print("\n\(metric.rawValue)")
        for app in metric.sort(apps).prefix(6) {
            print("  \(metric.value(app.usage))\t\(app.name)\t\(metric.detail(app.usage) ?? "")")
        }
    }
} else {
    UsageMonitorApp.main()
}
