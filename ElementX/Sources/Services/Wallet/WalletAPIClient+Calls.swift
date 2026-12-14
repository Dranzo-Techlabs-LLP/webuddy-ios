//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Foundation

/// Clariva: PushKit registration. The Wallet API rings a registered iPhone with a VoIP push when a
/// one-to-one call starts, so the call shows on the lock screen even when Clariva isn't running.
/// Both routes are behind `ClarivaUserGuard` (the session's Matrix access token).
extension WalletAPIClient {
    /// `POST v1/calls/voip-token`.
    func registerVoIPToken(_ token: String, environment: String, accessToken: String) async throws {
        try await sendIgnoringResponse("POST", path: ["v1", "calls", "voip-token"],
                                       body: VoIPTokenRequest(token: token, environment: environment),
                                       bearerToken: accessToken)
    }

    /// `DELETE v1/calls/voip-token`.
    func unregisterVoIPToken(_ token: String, accessToken: String) async throws {
        try await sendIgnoringResponse("DELETE", path: ["v1", "calls", "voip-token"],
                                       body: VoIPTokenRequest(token: token, environment: nil),
                                       bearerToken: accessToken)
    }
}

struct VoIPTokenRequest: Encodable {
    let token: String
    /// "production" (TestFlight, App Store) or "sandbox" (built from Xcode).
    let environment: String?
}
