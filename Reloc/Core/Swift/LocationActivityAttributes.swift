import ActivityKit
import Foundation

@available(iOS 16.1, *)
public struct LocationActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var startedAt: Date
        public init(startedAt: Date) { self.startedAt = startedAt }
    }
    public var placeName: String
    public init(placeName: String) { self.placeName = placeName }
}
