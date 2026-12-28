import CoreLocation
import Foundation

public struct LiveLocationTelemetry: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let altitude: Double
    public let horizontalAccuracy: Double
    public let verticalAccuracy: Double
    public let speed: Double
    public let isSimulatedBySoftware: Bool?
    public let isProducedByAccessory: Bool?
    public let timestamp: Date
}

/// Lightweight CoreLocation observer used for "fly to current location", live inspection of
/// iOS `CLLocationSourceInformation` flags (`isSimulatedBySoftware` / `isProducedByAccessory`),
/// and sharing location callbacks from `BackgroundKeepAlive` during active sessions so iOS only
/// maintains a single `CLLocationManager` consumer.
@MainActor
public final class LiveCoreLocationMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published public private(set) var latest: LiveLocationTelemetry?
    @Published public private(set) var isMonitoring = false
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy

    /// Always holds the most recent telemetry even while UI publishing is throttled in the background.
    public private(set) var latestRaw: LiveLocationTelemetry?
    public var onTelemetryUpdate: ((LiveLocationTelemetry) -> Void)?

    private let manager = CLLocationManager()
    private var externalFeedActive = false
    private var ownManagerRunning = false
    private var pendingOneShot = false
    /// UI publish throttle: BestForNavigation + no distance filter delivers
    /// fixes at ~1 Hz or faster in bursts, and every `latest` write
    /// re-renders observers (map page, logs tab). Logic consumers still get
    /// every sample via `latestRaw` / `onTelemetryUpdate`; only the
    /// @Published UI copy is capped at 1 Hz, with source-flag changes
    /// (accessory/simulated) published immediately.
    private var lastUIPublishAt: TimeInterval = 0
    private var pendingUIFlush: DispatchWorkItem?

    public var isReducedAccuracy: Bool {
        (authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse)
            && accuracyAuthorization == .reducedAccuracy
    }

    public override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
    }

    /// Switches between consuming `BackgroundKeepAlive`'s single `CLLocationManager` feed
    /// (zero duplicate GPS consumer during active sessions) and running our own standalone manager.
    public func setExternalFeedActive(_ active: Bool) {
        guard externalFeedActive != active else { return }
        externalFeedActive = active
        if active {
            pendingOneShot = false
            if ownManagerRunning {
                manager.stopUpdatingLocation()
                ownManagerRunning = false
            }
            if !isMonitoring { isMonitoring = true }
        } else if isMonitoring != ownManagerRunning {
            isMonitoring = ownManagerRunning
        }
    }

    /// Feeds a `CLLocation` delivered by `BackgroundKeepAlive` without running a second manager.
    public func ingestExternalLocation(_ loc: CLLocation, publishToUI: Bool) {
        let snap = Self.makeTelemetry(from: loc)
        latestRaw = snap
        let flagsChanged = latest?.isProducedByAccessory != snap.isProducedByAccessory
            || latest?.isSimulatedBySoftware != snap.isSimulatedBySoftware
        if publishToUI || latest == nil || flagsChanged {
            publishLatestToUI(snap, force: latest == nil || flagsChanged)
        }
        onTelemetryUpdate?(snap)
    }

    private func publishLatestToUI(_ snap: LiveLocationTelemetry, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if force || now - lastUIPublishAt >= 1.0 {
            pendingUIFlush?.cancel()
            pendingUIFlush = nil
            lastUIPublishAt = now
            if latest != snap { latest = snap }
            return
        }
        // Trailing flush so the UI still lands on the newest fix within 1 s
        // (e.g. a one-shot fly-to fix arriving right after a publish).
        guard pendingUIFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingUIFlush = nil
            self.lastUIPublishAt = ProcessInfo.processInfo.systemUptime
            if let raw = self.latestRaw, self.latest != raw {
                self.latest = raw
            }
        }
        pendingUIFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, 1.0 - (now - lastUIPublishAt)), execute: work)
    }

    /// Syncs the most recent background telemetry into `@Published latest` when returning to foreground.
    public func flushLatestToUI() {
        pendingUIFlush?.cancel()
        pendingUIFlush = nil
        lastUIPublishAt = ProcessInfo.processInfo.systemUptime
        if let raw = latestRaw, latest != raw {
            latest = raw
        }
    }

    public func syncAuthorization(status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization) {
        if authorizationStatus != status {
            authorizationStatus = status
        }
        if accuracyAuthorization != accuracy {
            accuracyAuthorization = accuracy
        }
    }

    public func requestAndStart() {
        syncAuthorization(status: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        if manager.authorizationStatus == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        if !isMonitoring { isMonitoring = true }
        guard !externalFeedActive else { return }
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.startUpdatingLocation()
        ownManagerRunning = true
    }

    /// Gently nudges `locationd` to re-evaluate the navigation accuracy tier without dropping
    /// the active CoreLocation subscription (avoids triggering a spurious iAP2 `0xFFFC` stop).
    public func nudgeForAccessoryLock() {
        syncAuthorization(status: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        guard isMonitoring, !externalFeedActive else { return }
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isMonitoring, !self.externalFeedActive else { return }
            self.manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.manager.startUpdatingLocation()
            self.ownManagerRunning = true
        }
    }

    public func pulseForAccessoryLock(requestSingleFix: Bool = false) {
        _ = requestSingleFix
        syncAuthorization(status: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        guard !externalFeedActive else { return }
        manager.stopUpdatingLocation()
        ownManagerRunning = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isMonitoring, !self.externalFeedActive else { return }
            self.manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            self.manager.startUpdatingLocation()
            self.ownManagerRunning = true
        }
    }

    public func requestOneShot() {
        syncAuthorization(status: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
        guard !externalFeedActive else { return }
        let status = manager.authorizationStatus
        if status == .notDetermined {
            pendingOneShot = true
            manager.requestWhenInUseAuthorization()
            return
        }
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        pendingOneShot = false
        manager.requestLocation()
    }

    public func setBackgroundUpdates(_ enabled: Bool) {
        manager.allowsBackgroundLocationUpdates = enabled
    }

    public func freshSample(at now: Date = .now, since earliest: Date = .distantPast) -> LiveLocationTelemetry? {
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
              let latest = latestRaw ?? latest, latest.timestamp >= earliest,
              now.timeIntervalSince(latest.timestamp) <= 15 else { return nil }
        return latest
    }

    public func stop() {
        pendingOneShot = false
        if ownManagerRunning {
            manager.stopUpdatingLocation()
            ownManagerRunning = false
        }
        if !externalFeedActive, isMonitoring {
            isMonitoring = false
        }
    }

    private nonisolated static func makeTelemetry(from loc: CLLocation) -> LiveLocationTelemetry {
        LiveLocationTelemetry(
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitude: loc.altitude,
            horizontalAccuracy: loc.horizontalAccuracy,
            verticalAccuracy: loc.verticalAccuracy,
            speed: loc.speed,
            isSimulatedBySoftware: loc.sourceInformation?.isSimulatedBySoftware,
            isProducedByAccessory: loc.sourceInformation?.isProducedByAccessory,
            timestamp: loc.timestamp
        )
    }

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor in
            self.syncAuthorization(status: status, accuracy: accuracy)
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                if self.isMonitoring, !self.externalFeedActive {
                    self.manager.startUpdatingLocation()
                    self.ownManagerRunning = true
                } else if self.pendingOneShot, !self.externalFeedActive {
                    self.pendingOneShot = false
                    self.manager.requestLocation()
                }
            } else if status == .denied || status == .restricted {
                self.pendingOneShot = false
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let snap = Self.makeTelemetry(from: loc)
        Task { @MainActor in
            self.latestRaw = snap
            let flagsChanged = self.latest?.isProducedByAccessory != snap.isProducedByAccessory
                || self.latest?.isSimulatedBySoftware != snap.isSimulatedBySoftware
            self.publishLatestToUI(snap, force: self.latest == nil || flagsChanged)
            self.onTelemetryUpdate?(snap)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Ignore transient CoreLocation failures.
    }
}
