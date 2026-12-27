import ActivityKit
import SwiftUI
import WidgetKit

@available(iOS 16.1, *)
struct LocationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LocationActivityAttributes.self) { context in
            HStack(spacing: 10) {
                Image(systemName: "location.fill").foregroundColor(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("定位运行中").font(.headline)
                    Text(context.attributes.placeName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                    .font(.title3.monospacedDigit()).frame(width: 86, alignment: .trailing)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "location.fill").foregroundColor(.green)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text("定位运行中").font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.headline.monospacedDigit()).frame(width: 72, alignment: .trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.attributes.placeName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
            } compactLeading: {
                Image(systemName: "location.fill").foregroundColor(.green)
            } compactTrailing: {
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                    .font(.caption.monospacedDigit()).frame(width: 52)
            } minimal: {
                Image(systemName: "location.fill").foregroundColor(.green)
            }
        }
    }
}
