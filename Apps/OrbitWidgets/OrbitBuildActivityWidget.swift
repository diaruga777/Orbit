import ActivityKit
import SwiftUI
import WidgetKit
import OrbitCore

struct OrbitBuildActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CodeBuildActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                Label(context.attributes.title, systemImage: symbol(context))
                    .font(.headline)
                    .lineLimit(1)
                Text(stage(context))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if context.state.phase == .running {
                    ProgressView(value: context.state.progress)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: symbol(context))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        Text(stage(context)).font(.caption).lineLimit(2)
                        if context.state.phase == .running {
                            ProgressView(value: context.state.progress)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: symbol(context))
            } compactTrailing: {
                if isStale(context) {
                    Image(systemName: "pause")
                } else if context.state.phase == .running {
                    ProgressView(value: context.state.progress)
                        .progressViewStyle(.circular)
                        .frame(width: 17, height: 17)
                }
            } minimal: {
                Image(systemName: symbol(context))
            }
        }
    }

    private func isStale(_ context: ActivityViewContext<CodeBuildActivityAttributes>) -> Bool {
        context.state.phase == .running && context.isStale
    }

    private func stage(_ context: ActivityViewContext<CodeBuildActivityAttributes>) -> String {
        isStale(context) ? "Open Orbit for the latest status." : context.state.stage
    }

    private func symbol(_ context: ActivityViewContext<CodeBuildActivityAttributes>) -> String {
        isStale(context) ? "pause.circle" : context.state.symbol
    }
}
