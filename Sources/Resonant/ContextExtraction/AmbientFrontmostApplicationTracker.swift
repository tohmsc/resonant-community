import AppKit

/// The frontmost app for ambient polling, as last reported by
/// `NSWorkspace.didActivateApplicationNotification`.
///
/// Asking `NSWorkspace.shared.frontmostApplication` on every poll tick blocked
/// the main thread (APPLE-IOS-3P). Activation notifications only report
/// switches made after observation starts, so `begin()` reads the app that is
/// already frontmost once, off the main thread. An activation that lands
/// before that read returns is newer, so it wins.
@MainActor
final class AmbientFrontmostApplicationTracker {
    typealias Provider = @Sendable () -> NSRunningApplication?

    private(set) var application: NSRunningApplication?
    private var epoch: UInt64 = 0
    private let currentApplication: Provider

    init(currentApplication: @escaping Provider = { NSWorkspace.shared.frontmostApplication }) {
        self.currentApplication = currentApplication
    }

    /// Forgets the previous observation and seeds the current app off the
    /// main thread. The returned task finishes once the seed is applied or
    /// superseded.
    @discardableResult
    func begin() -> Task<Void, Never> {
        epoch &+= 1
        let epoch = epoch
        application = nil
        let currentApplication = currentApplication
        return Task { @MainActor [weak self] in
            let app = await Task.detached(priority: .utility) {
                currentApplication()
            }.value
            guard let self, self.epoch == epoch, self.application == nil else { return }
            self.application = app
        }
    }

    func activated(_ app: NSRunningApplication) {
        application = app
    }
}
