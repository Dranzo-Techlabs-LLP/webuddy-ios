//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import ActivityKit
import Foundation

/// Clariva: the Live Activity of an ongoing call (Dynamic Island and Lock Screen), shared by the
/// app, which starts it, and the CallActivity extension, which draws it.
struct CallActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When the other person joined. nil while the call is still ringing.
        var connectedAt: Date?
    }
    
    let callerName: String
    let isVideo: Bool
}
