import Foundation
import IOKit.ps

/// Battery charge, the time left, and how warm the Mac is.
struct PowerStatus {
    var charge: Int?                 // percent; nil on a Mac without a battery
    var pluggedIn = false
    var charging = false
    var minutesLeft: Int?            // to empty on battery, to full while charging; nil until macOS has an estimate
    var chipTemperature: Double?     // °C
    var batteryTemperature: Double?  // °C
    var thermalState = ProcessInfo.ThermalState.nominal

    /// The figure shown under "Battery left" or "Until full".
    var timeText: String {
        guard let charge else { return "No battery" }
        if pluggedIn && !charging { return "Plugged in" }
        guard let minutesLeft else { return "\(charge)%" }
        return minutesLeft >= 60 ? "\(minutesLeft / 60) h \(minutesLeft % 60) min" : "\(minutesLeft) min"
    }

    var timeTitle: String { charging ? "Until full" : "Battery left" }

    var heat: String {
        switch thermalState {
        case .nominal: "Temperature is normal"
        case .fair: "Running warm"
        case .serious: "Running hot, so macOS is slowing it down"
        case .critical: "Very hot"
        @unknown default: "Temperature state unknown"
        }
    }
}

struct Sensors {
    // macOS has no public way to read temperatures. These are the system's own sensor functions,
    // looked up by name so the app still runs if Apple changes them.
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias Match = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias Services = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias Property = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias Event = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias Value = @convention(c) (AnyObject, Int32) -> Double

    private var client: AnyObject?
    private var chipSensors: [AnyObject] = []
    private var batterySensors: [AnyObject] = []
    private let copyEvent: Event?
    private let value: Value?

    init() {
        let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        func find<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: T.self) }
        }
        copyEvent = find("IOHIDServiceClientCopyEvent", as: Event.self)
        value = find("IOHIDEventGetFloatValue", as: Value.self)
        guard let create = find("IOHIDEventSystemClientCreate", as: Create.self),
              let match = find("IOHIDEventSystemClientSetMatching", as: Match.self),
              let services = find("IOHIDEventSystemClientCopyServices", as: Services.self),
              let property = find("IOHIDServiceClientCopyProperty", as: Property.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        self.client = client
        _ = match(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)   // temperature sensors
        for service in services(client)?.takeRetainedValue() as [AnyObject]? ?? [] {
            let name = property(service, "Product" as CFString)?.takeRetainedValue() as? String ?? ""
            if name.hasPrefix("PMU tdie") { chipSensors.append(service) }
            if name == "gas gauge battery" { batterySensors.append(service) }
        }
    }

    private func average(_ sensors: [AnyObject]) -> Double? {
        guard let copyEvent, let value else { return nil }
        let readings = sensors.compactMap { sensor -> Double? in
            guard let event = copyEvent(sensor, 15, 0, 0)?.takeRetainedValue() else { return nil }
            let degrees = value(event, 15 << 16)
            return degrees > 0 && degrees < 130 ? degrees : nil
        }
        return readings.isEmpty ? nil : readings.reduce(0, +) / Double(readings.count)
    }

    func read() -> PowerStatus {
        var status = PowerStatus()
        status.chipTemperature = average(chipSensors)
        status.batteryTemperature = average(batterySensors)
        status.thermalState = ProcessInfo.processInfo.thermalState

        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]? else { return status }
        for source in sources {
            guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = details[kIOPSCurrentCapacityKey] as? Int,
                  let full = details[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            status.charge = now * 100 / full
            status.pluggedIn = details[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            status.charging = details[kIOPSIsChargingKey] as? Bool ?? false
            let minutes = details[status.charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int ?? -1
            status.minutesLeft = minutes > 0 ? minutes : nil
        }
        return status
    }
}
