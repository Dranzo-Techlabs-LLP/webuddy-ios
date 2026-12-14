//
// Copyright 2025 Element Creations Ltd.
// Copyright 2022-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Foundation
import UIKit

enum DeactivateAccountScreenViewModelAction {
    case accountDeactivated
}

struct DeactivateAccountScreenViewState: BindableState {
    let info: AttributedString
    /// Clariva: upstream's wording describes a deactivation, but here the account is really deleted.
    let infoPoints = [AttributedString("Delete your profile, your sign-in details and any saved bank details."),
                      AttributedString("Sign you out on every device and remove you from all chats."),
                      AttributedString("Close your wallet. Use any remaining credits and finish open sessions first.")]
    let retentionNotice = "People you chatted with keep the messages you already sent them. We keep payment and tax records only for as long as the law requires."
    
    /// Clariva: whether the account re-authenticates with Google (no password) rather than a password.
    /// nil while loading or when the API couldn't tell, in which case deactivation isn't possible.
    var isGoogleAccount: Bool?
    /// Clariva: a fresh Google ID token or Apple identity token is held, proving ownership of an
    /// account without a password (made with Google or Apple).
    var hasGoogleToken = false
    /// Which provider re-authorised: shown in the confirmation row.
    var authorizedProvider = "Google"
    /// The presentation anchor used for Google Sign-In.
    var window: UIWindow?
    
    var bindings = DeactivateAccountScreenViewStateBindings()
    
    /// Exactly one proof is required: a password for an email account, a Google token for a Google one.
    var canSubmit: Bool {
        switch isGoogleAccount {
        case .none:
            false
        case .some(true):
            hasGoogleToken
        case .some(false):
            !bindings.password.isEmpty
        }
    }
    
    init() {
        let boldPlaceholder = "{bold}"
        var attributedString = AttributedString("Deleting your account is \(boldPlaceholder) and can't be undone. It will:")
        var boldString = AttributedString("permanent")
        boldString.bold()
        attributedString.replace(boldPlaceholder, with: boldString)
        info = attributedString
    }
}

struct DeactivateAccountScreenViewStateBindings {
    var password = ""
    var alertInfo: AlertInfo<DeactivateAccountScreenAlert>?
}

enum DeactivateAccountScreenAlert {
    case confirmation
    case deactivationFailed
    case googleAuthorizationFailed
}

enum DeactivateAccountScreenViewAction {
    case deactivate
    /// Clariva: re-authorise with Google instead of entering a password.
    case authorizeWithGoogle
    /// Clariva: the outcome of re-authorising with Apple (the button presents the sheet itself).
    case authorizedWithApple(ClarivaAppleSignInResult)
    case updateWindow(UIWindow)
}
