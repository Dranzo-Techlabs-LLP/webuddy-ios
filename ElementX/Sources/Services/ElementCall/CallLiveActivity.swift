//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import ActivityKit
import Combine
import UIKit

/// Clariva: shows an ongoing call in the Dynamic Island and on the Lock Screen while the app is in
/// the background. The system call pill isn't available: calls run in Element Call's web view,
/// which can't share its media with a CallKit call (see `ElementCallService.setupCallSession`).
@MainActor
final class CallLiveActivity {
    private var activity: Activity<CallActivityAttributes>?
    private var connectedAt: Date?
    private var isEnded = false
    /// A Live Activity can only start in the foreground, so a call answered on the Lock Screen gets
    /// its one when the app is next opened.
    private var retryCancellable: AnyCancellable?
    
    func start(callerName: String, isVideo: Bool) {
        guard activity == nil, !isEnded, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(attributes: CallActivityAttributes(callerName: callerName, isVideo: isVideo),
                                            content: .init(state: .init(connectedAt: connectedAt), staleDate: nil))
            retryCancellable = nil
        } catch {
            MXLog.warning("Couldn't start the call's Live Activity yet: \(error)")
            retryCancellable = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .first()
                .sink { [weak self] _ in self?.start(callerName: callerName, isVideo: isVideo) }
        }
    }
    
    /// Starts the duration timer. Only the first call counts.
    func markConnected() {
        guard connectedAt == nil else { return }
        let connectedAt = Date.now
        self.connectedAt = connectedAt
        guard let activity else { return }
        Task {
            await activity.update(.init(state: .init(connectedAt: connectedAt), staleDate: nil))
        }
    }
    
    func end() {
        isEnded = true
        retryCancellable = nil
        guard let activity else { return }
        self.activity = nil
        Task {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
    
    /// Ends activities left behind by a call that was running when the app was terminated.
    static func endAll() {
        Task {
            for activity in Activity<CallActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
