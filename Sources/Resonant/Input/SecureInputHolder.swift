import AppKit
import Darwin
import IOKit

/// The process that currently has macOS Secure Keyboard Entry turned on.
/// `IsSecureEventInputEnabled()` only says that someone holds it; the
/// console session record in the IO registry says who.
struct SecureInputHolder: Equatable {
    let pid: pid_t
    let name: String

    /// macOS's own login window can keep Secure Input after a lock screen or
    /// password prompt. No app of the user's is open to close; a lock and
    /// unlock or a logout releases it.
    var isLoginWindow: Bool {
        name.caseInsensitiveCompare("loginwindow") == .orderedSame
    }

    static func current() -> SecureInputHolder? {
        guard let pid = secureInputPID() else { return nil }
        return SecureInputHolder(pid: pid, name: processName(pid) ?? "pid \(pid)")
    }

    static func secureInputPID(
        consoleUsers: [[String: Any]]? = Self.consoleUsers()
    ) -> pid_t? {
        for session in consoleUsers ?? [] {
            if let pid = (session["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 {
                return pid
            }
        }
        return nil
    }

    private static func consoleUsers() -> [[String: Any]]? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        return value as? [[String: Any]]
    }

    private static func processName(_ pid: pid_t) -> String? {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName, !name.isEmpty {
            return name
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(cString: buffer)
        return name.isEmpty ? nil : name
    }
}

extension SecureInputHolder {
    /// What to tell the user when Secure Input blocked a paste.
    static func blockedPasteMessage(holder: SecureInputHolder?) -> String {
        guard let holder else {
            return "Secure Keyboard Entry is on, which blocks pasting. Close password prompts or turn it off in Terminal, then try again."
        }
        if holder.isLoginWindow {
            return "macOS left Secure Keyboard Entry on, which blocks pasting. Lock and unlock your Mac (⌃⌘Q), or log out, then try again."
        }
        return "\(holder.name) has Secure Keyboard Entry on, which blocks pasting. Close its password field or turn it off, then try again."
    }
}
