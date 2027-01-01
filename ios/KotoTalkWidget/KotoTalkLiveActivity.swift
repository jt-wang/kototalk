import ActivityKit
import SwiftUI
import WidgetKit

@main
struct KotoTalkWidgetBundle: WidgetBundle {
  var body: some Widget {
    KotoTalkLiveActivity()
  }
}

private let kotoCobalt = Color(red: 43.0 / 255.0, green: 91.0 / 255.0, blue: 246.0 / 255.0)
private let kotoCobaltLight = Color(red: 129.0 / 255.0, green: 159.0 / 255.0, blue: 1.0)

struct KotoTalkLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: KotoTalkActivityAttributes.self) { context in
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Circle()
            .fill(kotoCobalt)
            .frame(width: 8, height: 8)
          Text("KotoTalk")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
          Text(context.state.modeTitle)
            .font(.caption2.weight(.medium))
            .foregroundStyle(kotoCobaltLight)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(kotoCobalt.opacity(0.22), in: Capsule())
          Spacer()
          Text(context.attributes.startedAt, style: .timer)
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.75))
            .multilineTextAlignment(.trailing)
        }

        if !context.state.translatedLine.isEmpty {
          Text(context.state.translatedLine)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(2)
        } else if !context.state.originalLine.isEmpty {
          Text(context.state.originalLine)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(2)
        } else {
          Text(context.state.statusText)
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.65))
            .lineLimit(1)
        }

        if !context.state.translatedLine.isEmpty && !context.state.originalLine.isEmpty {
          Text(context.state.originalLine)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.62))
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 14)
      .activityBackgroundTint(Color(red: 16.0 / 255.0, green: 16.0 / 255.0, blue: 18.0 / 255.0))
      .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 6) {
            Circle()
              .fill(kotoCobalt)
              .frame(width: 7, height: 7)
            Text("KotoTalk")
              .font(.caption.weight(.semibold))
            Text(context.state.modeTitle)
              .font(.caption2)
              .foregroundStyle(kotoCobaltLight)
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          Text(context.attributes.startedAt, style: .timer)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 4) {
            let primary = !context.state.translatedLine.isEmpty
              ? context.state.translatedLine
              : (!context.state.originalLine.isEmpty ? context.state.originalLine : context.state.statusText)
            Text(primary)
              .font(.subheadline.weight(.medium))
              .lineLimit(2)
            if !context.state.translatedLine.isEmpty && !context.state.originalLine.isEmpty {
              Text(context.state.originalLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, 4)
        }
      } compactLeading: {
        Image(systemName: "waveform")
          .font(.caption2.weight(.bold))
          .foregroundStyle(kotoCobaltLight)
      } compactTrailing: {
        Text(context.attributes.startedAt, style: .timer)
          .font(.caption2.monospacedDigit())
          .frame(maxWidth: 44)
      } minimal: {
        Image(systemName: "waveform")
          .font(.caption2.weight(.bold))
          .foregroundStyle(kotoCobaltLight)
      }
      .keylineTint(kotoCobalt)
    }
  }
}
