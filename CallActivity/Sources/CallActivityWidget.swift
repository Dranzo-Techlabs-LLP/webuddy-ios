//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CallActivityBundle: WidgetBundle {
    var body: some Widget {
        CallActivityWidget()
    }
}

/// Clariva: an ongoing call in the Dynamic Island and on the Lock Screen, like a phone call: a
/// green phone with the call's duration. Tapping it returns to the call.
struct CallActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CallActivityAttributes.self) { context in
            HStack(spacing: 12) {
                CallIcon(isVideo: context.attributes.isVideo)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.callerName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(context.attributes.isVideo ? "Clariva video call" : "Clariva voice call")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                CallDuration(connectedAt: context.state.connectedAt)
                    .font(.title3.monospacedDigit())
            }
            .padding()
            .activityBackgroundTint(Color.black.opacity(0.8))
            .activitySystemActionForegroundColor(.green)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CallIcon(isVideo: context.attributes.isVideo)
                        .font(.title2)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CallDuration(connectedAt: context.state.connectedAt)
                        .font(.title3.monospacedDigit())
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.callerName)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.attributes.isVideo ? "Video call · tap to return" : "Voice call · tap to return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } compactLeading: {
                CallIcon(isVideo: context.attributes.isVideo)
            } compactTrailing: {
                CallDuration(connectedAt: context.state.connectedAt)
                    .monospacedDigit()
                    .frame(maxWidth: 52)
            } minimal: {
                CallIcon(isVideo: context.attributes.isVideo)
            }
            .keylineTint(.green)
        }
    }
}

private struct CallIcon: View {
    let isVideo: Bool
    
    var body: some View {
        Image(systemName: isVideo ? "video.fill" : "phone.fill")
            .foregroundStyle(.green)
    }
}

/// Counts up from the moment the other person joined, like the system's call timer.
private struct CallDuration: View {
    let connectedAt: Date?
    
    var body: some View {
        if let connectedAt {
            Text(timerInterval: connectedAt...Date.distantFuture, countsDown: false)
                .foregroundStyle(.green)
                .multilineTextAlignment(.trailing)
        } else {
            Text("Calling")
                .foregroundStyle(.green)
        }
    }
}
