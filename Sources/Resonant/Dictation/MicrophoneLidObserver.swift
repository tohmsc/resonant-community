import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// Observes lid changes without modifying microphone preferences. The shared
/// routing policy excludes the internal microphone while the lid is closed.
@MainActor
final class MicrophoneLidObserver {
    private static let log = Logger.resonant("MicrophoneLid")
    private nonisolated static let clamshellPropertyKey = "AppleClamshellState"
    var onChange: (() -> Void)?

    private var rootDomainService: io_service_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notificationIterator: io_object_t = 0
    private var lidClosed = false
    private var isStarted = false

    func start() {
        guard !isStarted else { return }
        isStarted = true
        lidClosed = Self.readLidClosed() ?? false
        installLidObserver()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        removeLidObserver()
    }

    // MARK: - IOKit observation

    private func installLidObserver() {
        let port = kIOMainPortDefault
        let service = IOServiceGetMatchingService(port, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else {
            Self.log.warning("Could not match IOPMrootDomain; clamshell switch disabled")
            return
        }
        rootDomainService = service

        let notifyPort = IONotificationPortCreate(port)
        notificationPort = notifyPort
        if let notifyPort,
           let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, _, _ in
            guard let refcon else { return }
            let switcher = Unmanaged<MicrophoneLidObserver>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                switcher.handleInterestEvent()
            }
        }

        let result = IOServiceAddInterestNotification(
            notifyPort,
            service,
            kIOGeneralInterest,
            callback,
            context,
            &notificationIterator
        )
        if result != KERN_SUCCESS {
            Self.log.error("IOServiceAddInterestNotification failed: \(result)")
        }
    }

    private func removeLidObserver() {
        if notificationIterator != 0 {
            IOObjectRelease(notificationIterator)
            notificationIterator = 0
        }
        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if rootDomainService != 0 {
            IOObjectRelease(rootDomainService)
            rootDomainService = 0
        }
    }

    private func handleInterestEvent() {
        let nextLidClosed = Self.readLidClosed() ?? false
        guard nextLidClosed != lidClosed else { return }
        lidClosed = nextLidClosed
        Self.log.info("Lid state changed, closed=\(nextLidClosed)")
        onChange?()
    }

    // MARK: - Lid state probe

    nonisolated static func readLidClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        guard let unmanaged = IORegistryEntryCreateCFProperty(
            service,
            clamshellPropertyKey as CFString,
            kCFAllocatorDefault,
            0
        ) else {
            return nil
        }
        let value = unmanaged.takeRetainedValue()
        return (value as? NSNumber)?.boolValue
    }
}
