import Foundation
import os

extension PassiveVoiceEnrollment {
    /// Posted (on any thread) when a dictation first produced the local
    /// voice profile. Never posted again once a profile exists.
    nonisolated static let didEnrollNotification = Notification.Name("PassiveVoiceEnrollment.didEnroll")

    /// The first voiceprint on this device was just saved: the indicator
    /// says so, once.
    static func noteFirstEnrollment(duration: TimeInterval) {
        log.info("Passively enrolled local voice profile (duration=\(duration, privacy: .public)s)")
        NotificationCenter.default.post(name: didEnrollNotification, object: nil)
    }
}
