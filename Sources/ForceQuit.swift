import Darwin
import Foundation

/// Ends every process belonging to an app at once. Processes you own need no password. For any that
/// macOS won't let you end, its own administrator prompt is shown, so Usage Monitor never sees the password.
enum ForceQuit {
    enum Outcome: Equatable {
        case done
        case cancelled        // the password prompt was dismissed
        case failed(Int)      // how many processes are still running
    }

    static func run(_ pids: [pid_t]) -> Outcome {
        let targets = pids.filter { $0 > 1 && $0 != getpid() }
        var refused: [(pid: pid_t, started: String)] = []
        for pid in targets where kill(pid, SIGKILL) != 0 && errno == EPERM {
            if let started = startTime(of: pid) { refused.append((pid, started)) }
        }
        if !refused.isEmpty && !runAsAdministrator(command(for: refused)) { return .cancelled }
        guard !refused.isEmpty else { return .done }
        usleep(300_000)
        let left = refused.filter { startTime(of: $0.pid) == $0.started }.count
        return left == 0 ? .done : .failed(left)
    }

    /// A process number can be reused while the password prompt is open, so each one is only
    /// ended if it still has the same start time. Only numbers and dates go into the command.
    static func command(for processes: [(pid: pid_t, started: String)]) -> String {
        processes.map {
            "[ \"$(LC_ALL=C /bin/ps -o lstart= -p \($0.pid))\" = '\($0.started)' ] && /bin/kill -9 \($0.pid)"
        }.joined(separator: "; ") + "; true"
    }

    static func startTime(of pid: pid_t) -> String? {
        let output = launch("/bin/ps", ["-o", "lstart=", "-p", "\(pid)"])
        let text = output.text.trimmingCharacters(in: .newlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " :"))
        return !text.isEmpty && text.unicodeScalars.allSatisfy(allowed.contains) ? text : nil
    }

    private static func runAsAdministrator(_ command: String) -> Bool {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with prompt \"Usage Monitor needs your password to force quit this app.\" with administrator privileges"
        return launch("/usr/bin/osascript", ["-e", script]).status == 0
    }

    private static func launch(_ path: String, _ arguments: [String]) -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
