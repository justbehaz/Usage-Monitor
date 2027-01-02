import AppKit
import IOKit

enum LidChoice: String, CaseIterable, Identifiable {
    case waitForAI = "Stay awake for AI", sleep = "Sleep"
    var id: String { rawValue }
}

/// Decides what closing the lid does. Only the system setting `pmset disablesleep` keeps a closed MacBook
/// awake, and changing it needs an administrator. Setting up adds one rule that allows exactly that setting
/// to be turned on and off without a password, so it can follow the AI apps while the lid is shut.
@MainActor final class LidKeeper: ObservableObject {
    static let rulePath = "/etc/sudoers.d/usagemonitor"
    private static let grace: TimeInterval = 5 * 60   // how long after the last sign of work it stays awake

    @Published var choice = LidChoice(rawValue: UserDefaults.standard.string(forKey: "lidChoice") ?? "") ?? .waitForAI {
        didSet {
            UserDefaults.standard.set(choice.rawValue, forKey: "lidChoice")
            decide()
        }
    }
    @Published private(set) var isSetUp = FileManager.default.fileExists(atPath: LidKeeper.rulePath)
    @Published private(set) var working: [String] = []   // chosen apps and tools that look busy now
    @Published private(set) var holding = false          // sleep with the lid closed is switched off
    @Published private(set) var problem: String?

    /// The apps and command line tools that count as AI work. Chosen in Settings.
    @Published var apps = Set(UserDefaults.standard.stringArray(forKey: "aiApps") ?? []) {
        didSet { UserDefaults.standard.set(apps.sorted(), forKey: "aiApps") }
    }
    @Published var toolList = UserDefaults.standard.string(forKey: "aiTools") ?? "" {
        didSet { UserDefaults.standard.set(toolList, forKey: "aiTools") }
    }
    var tools: Set<String> {
        Set(toolList.split { $0 == "," || $0 == " " }.map(String.init))
    }

    private var history: [String: [Usage]] = [:]
    private var lastWork = Date.distantPast
    private var lastName = ""
    private var guarded = false   // too hot, or the battery is nearly empty
    private var changing = false
    private var watcher: Process?

    init() {
        // Left on by an earlier run that stopped unexpectedly.
        if UserDefaults.standard.bool(forKey: "lidHeld") { release() }
    }

    /// Called with every reading.
    func update(apps list: [AppUsage], tools toolUsage: [String: Usage], power: PowerStatus) {
        var latest = toolUsage
        for app in list where apps.contains(app.name) { latest[app.name, default: Usage()] += app.usage }
        history = latest.reduce(into: [:]) { $0[$1.key] = Array(((history[$1.key] ?? []) + [$1.value]).suffix(6)) }
        // macOS can't say when a question is finished, so it is judged from the last half minute:
        // a processor core 15% busy, or 2 KB a second going to and from the internet.
        working = history.filter { _, samples in
            let count = Double(samples.count)
            return samples.reduce(0) { $0 + $1.cpu } / count >= 0.15
                || samples.reduce(0) { $0 + $1.network } / count >= 2048
        }.keys.sorted()
        if let name = working.first {
            lastWork = Date()
            lastName = name
        }
        let lowBattery = !power.pluggedIn && (power.charge ?? 100) <= 10
        guarded = lowBattery || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        decide()
    }

    /// What is happening, in words.
    var status: String {
        if let problem { return problem }
        if choice == .sleep { return "Closing the lid puts the Mac to sleep, even if AI is working." }
        if !isSetUp { return "Needs a one-time setup. Until then, closing the lid sleeps the Mac." }
        if apps.isEmpty && tools.isEmpty { return "Choose your AI apps in Settings." }
        if guarded { return "Too hot or battery low, so closing the lid sleeps the Mac." }
        if !holding { return "No AI work right now, so closing the lid sleeps the Mac." }
        if let name = working.first { return "Staying awake with the lid closed: \(name) is working." }
        return "\(lastName) just finished. Staying awake a few more minutes."
    }

    private func decide() {
        let wanted = isSetUp && choice == .waitForAI && !guarded && Date().timeIntervalSince(lastWork) < Self.grace
        guard wanted != holding, !changing else { return }
        if wanted { hold() } else { release() }
    }

    private func hold() {
        changing = true
        Task {
            // A setting someone else turned on is left alone, and never turned off by us.
            let already = await Self.sleepIsDisabled()
            var ok = already
            if !already {
                UserDefaults.standard.set(true, forKey: "lidHeld")   // first, so a crash is still cleaned up
                ok = await Task.detached { Self.setSleepDisabled(true) }.value
                if ok { startWatcher() } else { UserDefaults.standard.set(false, forKey: "lidHeld") }
            }
            holding = ok
            problem = ok ? nil : "macOS didn't allow it. Remove and set up again in Settings."
            changing = false
        }
    }

    /// Lets the Mac sleep again. If the lid is already shut, sleeps it now.
    func release() {
        holding = false
        guard UserDefaults.standard.bool(forKey: "lidHeld") else { return }
        guard Self.setSleepDisabled(false) else { return }
        UserDefaults.standard.set(false, forKey: "lidHeld")
        watcher?.terminate()
        watcher = nil
        if NSApp?.isRunning == true && Self.lidIsClosed && !Self.hasExternalDisplay {
            _ = Self.run("/usr/bin/pmset", ["sleepnow"])
        }
    }

    /// Turns the setting off if Usage Monitor ends without doing it itself.
    private func startWatcher() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while /bin/kill -0 \(getpid()) 2>/dev/null; do /bin/sleep 5; done; /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0"]
        try? process.run()
        watcher = process
    }

    // MARK: Setting up

    func setUp() {
        let user = NSUserName()
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard !user.isEmpty, user != "ALL", user.allSatisfy(allowed.contains) else {
            problem = "This user name can't be used for the setup."
            return
        }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        // Checked by visudo before it is put in place, because a broken rule file would stop sudo working.
        let script = """
        set -e
        umask 077
        t=$(/usr/bin/mktemp /private/tmp/usagemonitor.XXXXXX)
        trap '/bin/rm -f "$t"' EXIT
        /usr/bin/printf '%s\\n' '\(rule)' > "$t"
        /usr/sbin/chown root:wheel "$t"
        /bin/chmod 0440 "$t"
        /usr/sbin/visudo -cf "$t"
        /bin/mv -f "$t" \(Self.rulePath)
        """
        asAdministrator(script, why: "Usage Monitor needs your password once, to control whether the Mac sleeps when the lid closes.")
    }

    func remove() {
        release()
        asAdministrator("/bin/rm -f \(Self.rulePath)", why: "Usage Monitor needs your password to remove its lid setting.")
    }

    private func asAdministrator(_ shell: String, why: String) {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let script = "do shell script \(quoted(shell)) with prompt \(quoted(why)) with administrator privileges"
        Task {
            _ = await Task.detached { Self.run("/usr/bin/osascript", ["-e", script]) }.value
            isSetUp = FileManager.default.fileExists(atPath: Self.rulePath)
            problem = nil
            decide()
        }
    }

    // MARK: The system

    private nonisolated static func setSleepDisabled(_ on: Bool) -> Bool {
        run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]).status == 0
    }

    private static func sleepIsDisabled() async -> Bool {
        await Task.detached {
            run("/usr/bin/pmset", ["-g"]).text.split(separator: "\n").contains {
                $0.split(whereSeparator: \.isWhitespace).map(String.init) == ["SleepDisabled", "1"]
            }
        }.value
    }

    static var lidIsClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool ?? false
    }

    static var hasExternalDisplay: Bool {
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(8, &displays, &count)
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    private nonisolated static func run(_ path: String, _ arguments: [String]) -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
