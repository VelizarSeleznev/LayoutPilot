import Darwin
import Foundation

/// Finds coding agents running directly in a terminal tab, without herdr.
///
/// Reads the kernel's process table: every terminal device under the terminal application, and
/// the command line of the process group in its foreground.
enum TerminalAgentDetector {
    struct Process: Equatable {
        var pid: pid_t
        var parent: pid_t
        var group: pid_t
        var foregroundGroup: pid_t
        var device: Int32
    }

    struct Terminal: Equatable {
        /// The device name, e.g. `ttys004`.
        var name: String
        /// `nil` for a shell or any other program.
        var agent: String?
    }

    static let agentNames: Set<String> = [
        "claude", "codex", "omp", "opencode", "gemini", "aider", "amp", "pi", "droid", "cursor-agent",
    ]
    private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "uv"]

    /// The agent an argument vector starts, looking through script interpreters.
    static func agentName(arguments: [String]) -> String? {
        guard let first = arguments.first else { return nil }
        let program = baseName(first)
        if agentNames.contains(program) { return program }
        guard interpreters.contains(program),
              let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
        let name = baseName(script)
        return agentNames.contains(name) ? name : nil
    }

    private static func baseName(_ path: String) -> String {
        var name = path.split(separator: "/").last.map(String.init) ?? path
        for suffix in [".js", ".mjs", ".py"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        return name
    }

    /// One entry per terminal device that belongs to `terminalPID`.
    static func terminals(
        under terminalPID: pid_t,
        processes: [Process] = allProcesses(),
        deviceName: (Int32) -> String? = deviceName(_:),
        arguments: (pid_t) -> [String] = arguments(of:)
    ) -> [Terminal] {
        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }, uniquingKeysWith: { first, _ in first })
        func belongs(_ pid: pid_t) -> Bool {
            var current = pid
            for _ in 0..<64 {
                if current == terminalPID { return true }
                guard let parent = parents[current], parent > 1 else { return false }
                current = parent
            }
            return false
        }

        let attached = processes.filter { $0.device != -1 && $0.device != 0 && belongs($0.pid) }
        return Dictionary(grouping: attached, by: \.device)
            .compactMap { device, members in
                guard let name = deviceName(device) else { return nil }
                let foreground = members
                    .filter { $0.group == $0.foregroundGroup }
                    .sorted { $0.pid < $1.pid }
                let agent = foreground.compactMap { agentName(arguments: arguments($0.pid)) }.first
                return Terminal(name: name, agent: agent)
            }
            .sorted { $0.name < $1.name }
    }

    /// The terminal that has the keyboard. With several tabs that disagree, `focusedDevice`
    /// asks the terminal application which one it is.
    static func focused(among terminals: [Terminal], focusedDevice: () -> String?) -> Terminal? {
        guard let first = terminals.first else { return nil }
        if terminals.count == 1 { return first }
        if terminals.allSatisfy({ $0.agent == nil }) { return Terminal(name: "shell", agent: nil) }
        guard let device = focusedDevice() else { return nil }
        let name = device.split(separator: "/").last.map(String.init) ?? device
        return terminals.first { $0.name == name }
    }

    /// Asks the terminal through its scripting interface. macOS asks the user for permission once.
    static func focusedDevice(bundleID: String) -> String? {
        let source: String
        switch bundleID {
        case "com.mitchellh.ghostty":
            source = "tty of focused terminal of selected tab of front window"
        case "com.apple.Terminal":
            source = "tty of selected tab of front window"
        case "com.googlecode.iterm2":
            source = "tty of current session of current window"
        default:
            return nil
        }
        return BrowserURLService.runCachedAppleScript(
            "tell application id \"\(bundleID)\" to get \(source)"
        )
    }

    // MARK: - Process table

    static func allProcesses() -> [Process] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return [] }
        // Processes can start between the two calls.
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        size = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }
        return buffer.prefix(size / MemoryLayout<kinfo_proc>.stride).map { info in
            Process(
                pid: info.kp_proc.p_pid,
                parent: info.kp_eproc.e_ppid,
                group: info.kp_eproc.e_pgid,
                foregroundGroup: info.kp_eproc.e_tpgid,
                device: info.kp_eproc.e_tdev
            )
        }
    }

    static func deviceName(_ device: Int32) -> String? {
        devname(device, S_IFCHR).map { String(cString: $0) }
    }

    /// The first few arguments of a process of the same user.
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        return parseArguments(Array(buffer.prefix(size)))
    }

    /// `KERN_PROCARGS2`: argument count, executable path, padding, then the arguments.
    static func parseArguments(_ buffer: [UInt8], limit: Int = 6) -> [String] {
        guard buffer.count > 4 else { return [] }
        let count = Int(buffer[0]) | Int(buffer[1]) << 8 | Int(buffer[2]) << 16 | Int(buffer[3]) << 24
        var index = 4
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while index < buffer.count, result.count < min(count, limit) {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            result.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return result
    }
}
