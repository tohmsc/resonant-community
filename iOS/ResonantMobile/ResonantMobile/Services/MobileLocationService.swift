import CoreLocation
import Foundation
import Observation

/// Pure, offline-safe place extraction and meeting auto-title formatting.
enum MeetingAutoTitleFormatter {
    struct ResolvedPlace: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case venue
            case area
        }

        let name: String
        let kind: Kind
    }

    static func extractPlace(
        areasOfInterest: [String]?,
        name: String?,
        thoroughfare: String?,
        subLocality: String?,
        locality: String?
    ) -> ResolvedPlace? {
        if let poi = areasOfInterest?.compactMap(clean).first {
            return ResolvedPlace(name: poi, kind: .venue)
        }
        if let cleanedName = clean(name),
           !looksLikeBareStreetAddress(cleanedName),
           cleanedName.caseInsensitiveCompare(clean(thoroughfare) ?? "") != .orderedSame,
           cleanedName.caseInsensitiveCompare(clean(locality) ?? "") != .orderedSame {
            return ResolvedPlace(name: cleanedName, kind: .venue)
        }
        if let neighborhood = clean(subLocality) {
            return ResolvedPlace(name: neighborhood, kind: .area)
        }
        if let city = clean(locality) {
            return ResolvedPlace(name: city, kind: .area)
        }
        if let street = clean(thoroughfare) {
            return ResolvedPlace(name: street, kind: .venue)
        }
        return nil
    }

    static func formatPlaceTitle(_ place: ResolvedPlace) -> String {
        switch place.kind {
        case .venue:
            return "Meeting at \(place.name)"
        case .area:
            return "Meeting in \(place.name)"
        }
    }

    static func fallbackTimeOfDayTitle(at date: Date = Date(), calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5..<12:
            return "Morning meeting"
        case 12..<17:
            return "Afternoon meeting"
        case 17..<21:
            return "Evening meeting"
        default:
            return "Late meeting"
        }
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func looksLikeBareStreetAddress(_ value: String) -> Bool {
        guard let first = value.first else { return false }
        return first.isNumber
    }
}

/// Optional, explicitly opt-in CoreLocation helper that names in-person recordings by venue or
/// neighborhood when recording starts and no calendar slot matches. Disabled by default so no
/// coordinates are ever sent to Apple Location Services unless the user turns it on.
@MainActor
@Observable
final class MobileLocationService: NSObject, CLLocationManagerDelegate {
    private static let enabledPreferenceKey = "resonant.mobile.locationAutoNamingEnabled"

    private(set) var authorizationStatus: CLAuthorizationStatus
    private(set) var lastPlace: MeetingAutoTitleFormatter.ResolvedPlace?
    private(set) var isLocationNamingEnabled: Bool

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var lastResolvedAt: Date?
    @ObservationIgnored private var pendingContinuations: [CheckedContinuation<CLLocation?, Never>] = []
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var locationTimeoutTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.authorizationStatus = manager.authorizationStatus
        self.isLocationNamingEnabled = defaults.bool(forKey: Self.enabledPreferenceKey)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    var isEnabledAndAuthorized: Bool {
        isLocationNamingEnabled && isAuthorized
    }

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    func setLocationNamingEnabled(_ enabled: Bool) {
        isLocationNamingEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledPreferenceKey)
        if !enabled {
            clearCachedPlaceAndCancelPending()
        } else {
            refreshAuthorizationStatus()
            if authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            }
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = manager.authorizationStatus
        if !isAuthorized {
            clearCachedPlaceAndCancelPending()
        }
    }

    func requestWhenInUseAuthorization() {
        setLocationNamingEnabled(true)
    }

    /// Resolves the current venue or neighborhood when explicitly enabled and authorized.
    /// The entire lookup (location fix + reverse geocode) is bounded by `timeoutSeconds`,
    /// cancels cleanly on task cancellation, and degrades silently offline.
    func resolveCurrentPlace(timeoutSeconds: TimeInterval = 3.5) async -> MeetingAutoTitleFormatter.ResolvedPlace? {
        refreshAuthorizationStatus()
        guard isEnabledAndAuthorized, !Task.isCancelled else { return nil }

        if let cached = lastPlace,
           let cachedAt = lastResolvedAt,
           Date().timeIntervalSince(cachedAt) < 180 {
            return cached
        }

        let deadline = Date().addingTimeInterval(max(0.5, timeoutSeconds))
        let location: CLLocation?
        if let recent = manager.location, abs(recent.timestamp.timeIntervalSinceNow) < 180 {
            location = recent
        } else {
            location = await requestOneShotLocation(timeoutSeconds: max(0.5, deadline.timeIntervalSinceNow))
        }

        guard let location,
              !Task.isCancelled,
              isEnabledAndAuthorized else {
            return nil
        }

        let geocodeBudget = deadline.timeIntervalSinceNow
        guard geocodeBudget > 0.1 else { return nil }

        let placemarks = await reverseGeocode(location: location, timeoutSeconds: geocodeBudget)

        // Re-verify opt-in, authorization, and cancellation after awaiting reverse geocoding
        // so a late response never repopulates `lastPlace` after permission/toggle revocation.
        refreshAuthorizationStatus()
        guard !Task.isCancelled,
              isEnabledAndAuthorized,
              let placemark = placemarks?.first,
              let resolved = MeetingAutoTitleFormatter.extractPlace(
                  areasOfInterest: placemark.areasOfInterest,
                  name: placemark.name,
                  thoroughfare: placemark.thoroughfare,
                  subLocality: placemark.subLocality,
                  locality: placemark.locality
              ) else {
            return nil
        }

        lastPlace = resolved
        lastResolvedAt = Date()
        return resolved
    }

    private func reverseGeocode(location: CLLocation, timeoutSeconds: TimeInterval) async -> [CLPlacemark]? {
        guard !Task.isCancelled else { return nil }
        let geocoder = CLGeocoder()
        let gate = GeocodeCancelGate(geocoder: geocoder)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[CLPlacemark]?, Never>) in
                let box = GeocodeContinuationBox(continuation: continuation)
                let timerTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(max(0.1, timeoutSeconds)))
                    if !Task.isCancelled {
                        gate.cancel()
                    }
                }

                // Atomically check cancellation and invoke `reverseGeocodeLocation` under the gate lock
                // so cancellation can never slip between registering the cancel hook and starting the lookup.
                let started = gate.startAndInvoke(onCancel: {
                    timerTask.cancel()
                    box.resume(with: nil)
                }) {
                    geocoder.reverseGeocodeLocation(location) { placemarks, _ in
                        timerTask.cancel()
                        gate.finish()
                        box.resume(with: placemarks)
                    }
                }

                if !started {
                    timerTask.cancel()
                    box.resume(with: nil)
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private func requestOneShotLocation(timeoutSeconds: TimeInterval) async -> CLLocation? {
        guard !Task.isCancelled else { return nil }
        let generationBox = GenerationCaptureBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if generationBox.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                let shouldRequest = pendingContinuations.isEmpty
                pendingContinuations.append(continuation)
                if shouldRequest {
                    requestGeneration &+= 1
                    let expectedGeneration = requestGeneration
                    if !generationBox.capture(expectedGeneration) {
                        finishPendingRequests(with: nil, expectedGeneration: expectedGeneration)
                        return
                    }
                    locationTimeoutTask?.cancel()
                    manager.requestLocation()
                    locationTimeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(max(0.5, timeoutSeconds)))
                        guard !Task.isCancelled,
                              let self,
                              self.requestGeneration == expectedGeneration else { return }
                        self.finishPendingRequests(with: nil, expectedGeneration: expectedGeneration)
                    }
                } else if !generationBox.capture(requestGeneration) {
                    finishPendingRequests(with: nil, expectedGeneration: requestGeneration)
                    return
                }
            }
        } onCancel: { [weak self] in
            let captured = generationBox.markCancelled()
            guard let captured else { return }
            Task { @MainActor [weak self] in
                self?.finishPendingRequests(with: nil, expectedGeneration: captured)
            }
        }
    }

    private func clearCachedPlaceAndCancelPending() {
        lastPlace = nil
        lastResolvedAt = nil
        finishPendingRequests(with: nil, expectedGeneration: requestGeneration)
    }

    private func finishPendingRequests(with location: CLLocation?, expectedGeneration: UInt64) {
        guard expectedGeneration == requestGeneration else { return }
        locationTimeoutTask?.cancel()
        locationTimeoutTask = nil
        guard !pendingContinuations.isEmpty else { return }
        requestGeneration &+= 1
        let continuations = pendingContinuations
        pendingContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(returning: location)
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if status != .authorizedWhenInUse && status != .authorizedAlways {
                self.clearCachedPlaceAndCancelPending()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.finishPendingRequests(with: latest, expectedGeneration: self.requestGeneration)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.finishPendingRequests(with: nil, expectedGeneration: self.requestGeneration)
        }
    }
}

private final class GeocodeCancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private let geocoder: CLGeocoder
    private var isCancelled = false
    private var isFinished = false
    private var onCancelAction: (@Sendable () -> Void)?

    init(geocoder: CLGeocoder) {
        self.geocoder = geocoder
    }

    /// Atomically checks cancellation, installs `onCancel`, and runs `invoke` while locked so
    /// `cancel()` cannot race between registration and starting `CLGeocoder.reverseGeocodeLocation`.
    func startAndInvoke(onCancel: @escaping @Sendable () -> Void, invoke: () -> Void) -> Bool {
        lock.withLock {
            if isCancelled {
                return false
            }
            self.onCancelAction = onCancel
            invoke()
            return true
        }
    }

    func finish() {
        lock.withLock {
            isFinished = true
            onCancelAction = nil
        }
    }

    func cancel() {
        let action: (@Sendable () -> Void)? = lock.withLock {
            isCancelled = true
            guard !isFinished else { return nil }
            let current = onCancelAction
            onCancelAction = nil
            return current
        }
        geocoder.cancelGeocode()
        action?()
    }
}

private final class GenerationCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64?
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// Captures the request generation. Returns `false` if already cancelled before capture.
    func capture(_ value: UInt64) -> Bool {
        lock.withLock {
            if cancelled {
                return false
            }
            generation = value
            return true
        }
    }

    func markCancelled() -> UInt64? {
        lock.withLock {
            cancelled = true
            return generation
        }
    }
}

private final class GeocodeContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[CLPlacemark]?, Never>?

    init(continuation: CheckedContinuation<[CLPlacemark]?, Never>) {
        self.continuation = continuation
    }

    func resume(with value: [CLPlacemark]?) {
        let taken: CheckedContinuation<[CLPlacemark]?, Never>? = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        taken?.resume(returning: value)
    }
}
