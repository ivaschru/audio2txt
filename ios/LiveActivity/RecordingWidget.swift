import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RecordingWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            HStack(spacing: 12) {
                indicator(context)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.state.pausedSeconds == nil ? "Идёт запись" : "На паузе")
                        .font(.subheadline)
                    clock(context)
                }
                Spacer(minLength: 0)
                controls(context)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .widgetURL(context.attributes.recordingURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { indicator(context) }
                DynamicIslandExpandedRegion(.trailing) { clock(context) }
                DynamicIslandExpandedRegion(.bottom) {
                    controls(context).frame(maxWidth: .infinity, alignment: .trailing)
                }
            } compactLeading: {
                indicator(context)
            } compactTrailing: {
                clock(context).font(.caption2.weight(.semibold))
            } minimal: {
                indicator(context)
            }
            .widgetURL(context.attributes.recordingURL)
        }
    }

    private func indicator(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        let paused = context.state.pausedSeconds != nil
        return Image(systemName: paused ? "pause.fill" : "circle.fill")
            .foregroundStyle(paused ? Color.primary : Color.red)
            .accessibilityLabel(paused ? "Запись на паузе" : "Идёт запись")
    }

    private func clock(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        Group {
            if let seconds = context.state.pausedSeconds {
                Text(Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)))
            } else {
                // SwiftUI advances this timer even if the app is suspended.
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func controls(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        let paused = context.state.pausedSeconds != nil
        return HStack(spacing: 8) {
            Button(intent: SetRecordingPaused(id: context.attributes.recordingID, pause: !paused)) {
                Image(systemName: paused ? "play.fill" : "pause.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel(paused ? "Продолжить запись" : "Пауза")
            Button(intent: StopRecordingActivity(id: context.attributes.recordingID)) {
                Image(systemName: "stop.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Остановить запись")
        }
        .buttonStyle(.borderless)
    }
}
