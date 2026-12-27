import ActivityKit
import Foundation

@MainActor
public final class LiveActivityManager {
    public static let shared = LiveActivityManager()
    private var startedAt: Date?
    private init() {}

    public func start(placeName: String) {
        guard #available(iOS 16.1, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if startedAt != nil { return }
        let start = Date()
        startedAt = start
        let attrs = LocationActivityAttributes(placeName: placeName)
        let state = LocationActivityAttributes.ContentState(startedAt: start)
        do {
            if #available(iOS 16.2, *) {
                _ = try Activity.request(attributes: attrs, content: .init(state: state, staleDate: nil))
            } else {
                _ = try Activity.request(attributes: attrs, contentState: state)
            }
        } catch {
            startedAt = nil
        }
    }

    public func end() {
        guard #available(iOS 16.1, *) else { return }
        startedAt = nil
        Task {
            for activity in Activity<LocationActivityAttributes>.activities {
                if #available(iOS 16.2, *) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                } else {
                    await activity.end(dismissalPolicy: .immediate)
                }
            }
        }
    }
}
