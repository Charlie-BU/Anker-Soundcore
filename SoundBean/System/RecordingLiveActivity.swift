import Foundation
#if os(iOS)
@preconcurrency import ActivityKit

struct SoundBeanRecordingAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var elapsedSeconds: Int
        var highlightCount: Int
        var liveSnippet: String
    }

    var deviceName: String
    var startedAt: Date
}

@MainActor
enum RecordingLiveActivityManager {
    private static var currentActivity: Activity<SoundBeanRecordingAttributes>?

    static func startIfSupported(deviceName: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attrs = SoundBeanRecordingAttributes(deviceName: deviceName, startedAt: .now)
        let initial = SoundBeanRecordingAttributes.ContentState(elapsedSeconds: 0, highlightCount: 0, liveSnippet: "正在录音…")
        currentActivity = try? Activity.request(
            attributes: attrs,
            content: .init(state: initial, staleDate: nil),
            pushType: nil
        )
    }

    static func update(elapsedSeconds: Int, highlightCount: Int, snippet: String) {
        guard currentActivity != nil else { return }
        let state = SoundBeanRecordingAttributes.ContentState(
            elapsedSeconds: elapsedSeconds,
            highlightCount: highlightCount,
            liveSnippet: String(snippet.suffix(60))
        )
        Task { @MainActor in
            await currentActivity?.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    static func stop() {
        guard let activity = currentActivity else { return }
        currentActivity = nil
        Task { @MainActor in
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
