//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import AVFoundation
import XCTest

@testable import ElementX

/// Only what doesn't need a real call: the simulator has no earpiece and WebKit isn't capturing.
@MainActor
class CallAudioRouterTests: XCTestCase {
    func testVoiceCallsDefaultToTheEarpieceAndVideoCallsToTheSpeaker() {
        XCTAssertEqual(CallAudioRouter(isVideoCall: false).defaultDeviceID, CallAudioRouter.earpieceID)
        XCTAssertEqual(CallAudioRouter(isVideoCall: true).defaultDeviceID, CallAudioRouter.speakerID)
    }
    
    /// Element Call adds its virtual earpiece only when a device is marked `forEarpiece`.
    func testElementCallIsOfferedTheSpeakerAndEarpiece() throws {
        let devices = CallAudioRouter(isVideoCall: false).availableDevices
        XCTAssertEqual(devices.last, .init(id: CallAudioRouter.speakerID, name: "Speaker", isSpeaker: true, forEarpiece: true))
        
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(devices.last), encoding: .utf8))
        XCTAssertTrue(json.contains("\"forEarpiece\":true"))
        XCTAssertTrue(json.contains("\"isSpeaker\":true"))
    }
    
    /// The call screen hides Element Call's "Handset Mode" overlay by its generated CSS class. Fails
    /// when an Element Call update renames it, which would bring the overlay back over voice calls.
    func testTheBundledElementCallHasTheHiddenHandsetOverlay() throws {
        let assets = AppSettings().elementCallBaseURL.deletingLastPathComponent().appending(path: "assets")
        let stylesheets = try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "css" }
        let css = try stylesheets.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        
        XCTAssertTrue(css.contains(".\(CallScreenJavaScriptMessageName.handsetOverlayClass){"))
        XCTAssertTrue(CallScreenJavaScriptMessageName.allCasesInjectionScript.contains(CallScreenJavaScriptMessageName.handsetOverlayClass))
    }
    
    /// Element Call's caller hangs up when its ring's lifetime ends. The build stretches it from 30 s
    /// to 60 s (Tools/Scripts/patch_element_call_ring_lifetime.sh), leaving time to answer on the Lock
    /// Screen, unlock and open Clariva.
    func testTheBundledElementCallRingsForAMinute() throws {
        let assets = AppSettings().elementCallBaseURL.deletingLastPathComponent().appending(path: "assets")
        let scripts = try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "js" }
        let javaScript = try scripts.map { try String(contentsOf: $0, encoding: .utf8) }.joined()

        XCTAssertTrue(javaScript.contains("sender_ts:Date.now(),lifetime:6e4"))
        XCTAssertFalse(javaScript.contains("sender_ts:Date.now(),lifetime:3e4"))
        // The same script caps the wait for the leave sound, which could keep the call screen open.
        XCTAssertTrue(javaScript.contains("await Promise.race([n,new Promise(e=>setTimeout(e,2e3))]);try{await t.api.transport.send(Ri.HangupCall,{})}"))
        XCTAssertFalse(javaScript.contains("await n;try{await t.api.transport.send(Ri.HangupCall,{})}"))
    }

    /// WebKit runs the call's audio in its own process and leaves this app's session in its default
    /// category, where no route can be chosen: the router sets it up for a call itself.
    func testChoosingADeviceSetsUpTheCallsAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.soloAmbient)
        defer { try? session.setCategory(.soloAmbient) }

        let router = CallAudioRouter(isVideoCall: true) { _ in }
        router.select(CallAudioRouter.speakerID)

        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertEqual(session.mode, .voiceChat)

        router.stop()
        XCTAssertEqual(session.category, .soloAmbient, "The session should be handed back after the call")
    }

    /// By the chosen device: while WebKit plays the call, the session reports the loudspeaker even when
    /// it's heard in the earpiece, which kept the screen on at the ear.
    func testTheProximitySensorFollowsTheChosenDevice() {
        defer { try? AVAudioSession.sharedInstance().setCategory(.soloAmbient) }
        var proximity: Bool?
        let router = CallAudioRouter(isVideoCall: false) { proximity = $0 }

        router.select(CallAudioRouter.earpieceID)
        XCTAssertEqual(proximity, true)
        // Element Call reports the same choice more than once.
        router.select(CallAudioRouter.earpieceID)
        XCTAssertEqual(proximity, true)

        router.select(CallAudioRouter.speakerID)
        XCTAssertEqual(proximity, false)

        router.select(CallAudioRouter.earpieceID)
        router.stop()
        XCTAssertEqual(proximity, false)
    }

    func testStoppingTurnsOffTheProximitySensorAndIgnoresLaterChoices() {
        var proximity: [Bool] = []
        let router = CallAudioRouter(isVideoCall: false) { proximity.append($0) }
        
        router.stop()
        router.select(CallAudioRouter.speakerID)
        
        XCTAssertEqual(proximity, [false])
        XCTAssertNil(router.selectedID)
        XCTAssertFalse(router.handleRouteChange(reason: .newDeviceAvailable))
    }
}
