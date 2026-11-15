import ActivityKit
import SwiftUI
import WidgetKit

/*
 * The running workout on the Lock Screen and in the Dynamic Island (and, through the compact
 * views, in an Apple Watch's Smart Stack). The app starts and updates it (LiveActivityPlugin.swift);
 * its Done button is WorkoutActivity.swift's DoneSetIntent. The views are App/WidgetViews.swift's.
 */
struct WorkoutLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkoutActivityAttributes.self) { context in
            LiveLockView(attributes: context.attributes, state: WorkoutLiveActivity.state(context))
                .activitySystemActionForegroundColor(Color(hex: context.attributes.accent) ?? .green)
        } dynamicIsland: { context in
            let accent = Color(hex: context.attributes.accent) ?? .green
            let state = WorkoutLiveActivity.state(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        LiveSetTitle(attributes: context.attributes, state: state)
                        if let c = state.cur {
                            // During a set the target stands on the right; during a rest the right is
                            // the countdown, and the set up next says its weight × reps here.
                            let resting = state.restRange != nil || state.restLeft != nil
                            Text(resting ? [c.setLine, c.target].filter { !$0.isEmpty }.joined(separator: " · ") : c.setLine)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if state.restRange != nil || state.restLeft != nil {
                        LiveRest(attributes: context.attributes, state: state, font: .title3)
                            .frame(maxWidth: 80, alignment: .trailing)
                            .padding(.trailing, 4)
                    } else if let c = state.cur {
                        Text(c.target).font(.subheadline.weight(.semibold)).lineLimit(1).padding(.trailing, 4)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LiveControls(attributes: context.attributes, state: state)
                }
            } compactLeading: {
                Image(systemName: "dumbbell.fill").foregroundStyle(accent)
            } compactTrailing: {
                LiveCompactTrailing(attributes: context.attributes, state: state)
            } minimal: {
                LiveMinimal(attributes: context.attributes, state: state)
            }
            .keylineTint(accent)
        }
    }

    /// The state to draw: once the rest's end has passed (the activity's stale date, set at it), the
    /// rest is over, and the set up next shows with its Done, not REST 0:00 until the app wakes.
    static func state(_ context: ActivityViewContext<WorkoutActivityAttributes>) -> WorkoutActivityAttributes.ContentState {
        context.state.shown(at: context.isStale ? .distantFuture : Date())
    }
}
