import AppKit

/// What the meeting detector needs to know about a running application.
protocol MeetingCandidateApplication {
    var bundleIdentifier: String? { get }
    var localizedName: String? { get }
}

extension NSRunningApplication: MeetingCandidateApplication {}

/// Finds the running applications that can host a meeting without reading
/// Launch Services on the main thread.
///
/// `NSRunningApplication.bundleIdentifier` can send a synchronous XPC request
/// to Launch Services. The detector used to read it for every running
/// application, several times each, on the main actor; while Launch Services
/// was slow that blocked the app for seconds (APPLE-IOS-90). The identifiers
/// and names are now read once per application on a background thread, and
/// only the filtering and sorting of those copies happens on the main actor.
enum MeetingCandidateApplications {
    /// An application with the properties the detector reads, copied once.
    struct Snapshot<Application> {
        let application: Application
        let bundleID: String?
        let name: String?
    }

    struct RunningApplications<Application> {
        let applications: [Snapshot<Application>]
        let frontmostBundleID: String?
    }

    private struct Unchecked<Value>: @unchecked Sendable {
        let value: Value
    }

    /// Copies `bundleIdentifier` and `localizedName` once per application.
    static func snapshots<Application: MeetingCandidateApplication>(
        of applications: [Application]
    ) -> [Snapshot<Application>] {
        applications.map {
            Snapshot(application: $0, bundleID: $0.bundleIdentifier, name: $0.localizedName)
        }
    }

    /// Reads the running applications and the frontmost one off the main
    /// thread. `NSRunningApplication` is documented as thread safe.
    static func running() async -> RunningApplications<NSRunningApplication> {
        await running(
            applications: { NSWorkspace.shared.runningApplications },
            frontmost: { NSWorkspace.shared.frontmostApplication }
        )
    }

    static func running<Application: MeetingCandidateApplication>(
        applications: @escaping @Sendable () -> [Application],
        frontmost: @escaping @Sendable () -> Application?
    ) async -> RunningApplications<Application> {
        await Task.detached(priority: .userInitiated) {
            Unchecked(value: RunningApplications(
                applications: snapshots(of: applications()),
                frontmostBundleID: frontmost()?.bundleIdentifier
            ))
        }.value.value
    }

    /// Applications that can host a meeting: the preferred one first, then
    /// the frontmost one, then the rest by name.
    static func ordered<Application>(
        _ running: RunningApplications<Application>,
        ownBundleID: String?,
        preferredBundleID: String?,
        canHostMeeting: (String?) -> Bool
    ) -> [Application] {
        let preferred = preferredBundleID?.lowercased()
        let frontmost = running.frontmostBundleID?.lowercased()

        return running.applications
            .filter { $0.bundleID != ownBundleID && canHostMeeting($0.bundleID) }
            .sorted { lhs, rhs in
                let lhsPreferred = lhs.bundleID?.lowercased() == preferred
                let rhsPreferred = rhs.bundleID?.lowercased() == preferred
                if lhsPreferred != rhsPreferred { return lhsPreferred }

                let lhsFrontmost = lhs.bundleID?.lowercased() == frontmost
                let rhsFrontmost = rhs.bundleID?.lowercased() == frontmost
                if lhsFrontmost != rhsFrontmost { return lhsFrontmost }

                return (lhs.name ?? "").localizedCaseInsensitiveCompare(rhs.name ?? "") == .orderedAscending
            }
            .map(\.application)
    }

    /// The first running application with `bundleID`, compared without case.
    static func first<Application>(
        in running: RunningApplications<Application>,
        bundleID: String
    ) -> Application? {
        let normalizedBundleID = bundleID.lowercased()
        return running.applications.first { $0.bundleID?.lowercased() == normalizedBundleID }?.application
    }
}
