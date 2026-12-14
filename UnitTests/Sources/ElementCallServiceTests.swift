//
// Copyright 2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial
// Please see LICENSE files in the repository root for full details.
//

import CallKit
import Clocks
import PushKit
import XCTest

@testable import ElementX

@MainActor
class ElementCallServiceTests: XCTestCase {
    var callProvider: CXProviderMock!
    var currentDate: Date!
    var testClock: TestClock<Duration>!
    var pushRegistry: PKPushRegistry!
    
    var service: ElementCallService!
    
    override func tearDown() {
        callProvider = nil
        currentDate = nil
        testClock = nil
        pushRegistry = nil
    }
    
    func testIncomingCall() async {
        setupService()
        
        XCTAssertFalse(callProvider.reportNewIncomingCallWithUpdateCompletionCalled)
        
        let expectation = XCTestExpectation(description: "Call accepted")
        
        let pkPushPayloadMock = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30)
        
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pkPushPayloadMock, for: .voIP) {
            expectation.fulfill()
        }
        
        await fulfillment(of: [expectation], timeout: 1)
        XCTAssertTrue(callProvider.reportNewIncomingCallWithUpdateCompletionCalled)
        // Without a known call type the call rings as a voice call.
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.update.hasVideo, false)
    }
    
    func testIncomingVideoCall() async {
        setupService()
        
        let expectation = XCTestExpectation(description: "Call accepted")
        
        let pkPushPayloadMock = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30)
        pkPushPayloadMock.dict[ElementCallServiceNotificationKey.isVideo.rawValue] = true
        
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pkPushPayloadMock, for: .voIP) {
            expectation.fulfill()
        }
        
        await fulfillment(of: [expectation], timeout: 1)
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.update.hasVideo, true)
    }
    
    func testIncomingCallIsUpgradedToVideo() async {
        setupService(roomCallType: "video")
        
        let expectation = XCTestExpectation(description: "Call updated")
        callProvider.reportCallWithUpdatedClosure = { _, update in
            XCTAssertTrue(update.hasVideo)
            expectation.fulfill()
        }
        
        let pkPushPayloadMock = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30)
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pkPushPayloadMock, for: .voIP) { }
        
        await fulfillment(of: [expectation], timeout: 1)
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.update.hasVideo, false)
    }
    
    func disabled_testCallIsTimingOut() async {
        setupService()
        
        XCTAssertFalse(callProvider.reportNewIncomingCallWithUpdateCompletionCalled)
        let expectation = XCTestExpectation(description: "Call accepted")
        
        let pushPayload = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 20)
        
        service.pushRegistry(pushRegistry,
                             didReceiveIncomingPushWith: pushPayload,
                             for: .voIP) {
            expectation.fulfill()
        }
        
        let expectation2 = XCTestExpectation(description: "Call ended unanswered")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            if reason == .unanswered {
                expectation2.fulfill()
            } else {
                XCTFail("Call should have ended as unanswered")
            }
        }
        
        await fulfillment(of: [expectation], timeout: 1)
        
        // advance past the timeout
        await testClock.advance(by: .seconds(30))
        await fulfillment(of: [expectation2], timeout: 1)
    }
    
    /// iOS stops delivering VoIP pushes to an app that doesn't report each one, so an expired ring is
    /// reported and ended straight away rather than ignored.
    func testExpiredRingIsReportedAndEndedStraightAway() async {
        setupService()
        
        let pushPayload = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 20)
        currentDate = currentDate.addingTimeInterval(60)
        
        await assertPushIsEndedStraightAway(pushPayload)
    }
    
    func testSecondRingForTheSameRoomIsEndedStraightAway() async {
        setupService()
        
        let firstRing = expectation(description: "First ring reported")
        service.pushRegistry(pushRegistry,
                             didReceiveIncomingPushWith: PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30),
                             for: .voIP) { firstRing.fulfill() }
        await fulfillment(of: [firstRing], timeout: 1)
        
        // e.g. the Wallet API's ring after the NSE already reported the Matrix ring.
        await assertPushIsEndedStraightAway(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
    }
    
    func testPushWithoutRoomIsStillReported() async {
        setupService()
        
        let pushPayload = PKPushPayloadMock()
        pushPayload.dict[ElementCallServiceNotificationKey.roomID.rawValue] = nil
        
        await assertPushIsEndedStraightAway(pushPayload)
    }
    
    /// The Wallet API's ring: no Matrix ring event, the expiry in epoch milliseconds, the type known.
    func testWalletAPIRing() async {
        setupService()
        
        let pushPayload = PKPushPayloadMock()
        pushPayload.dict[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] = nil
        pushPayload.dict[ElementCallServiceNotificationKey.roomDisplayName.rawValue] = "Dr. Ann"
        pushPayload.dict[ElementCallServiceNotificationKey.isVideo.rawValue] = NSNumber(value: true)
        pushPayload.dict[ElementCallServiceNotificationKey.expirationDate.rawValue] = NSNumber(value: currentDate.addingTimeInterval(45).timeIntervalSince1970 * 1000)
        
        let ringing = expectation(description: "Call reported")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("The call shouldn't have ended: \(reason.rawValue)")
        }
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pushPayload, for: .voIP) { ringing.fulfill() }
        await fulfillment(of: [ringing], timeout: 1)
        
        let update = callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.update
        XCTAssertEqual(update?.hasVideo, true)
        XCTAssertEqual(update?.localizedCallerName, "Dr. Ann")
    }
    
    func disabled_testLifetimeIsCapped() async throws {
        setupService()
        
        let expectation = expectation(description: "Call has ended unanswered")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            if reason == .unanswered {
                expectation.fulfill()
            } else {
                XCTFail("Call should have ended as unanswered")
            }
        }
        
        XCTAssertFalse(callProvider.reportNewIncomingCallWithUpdateCompletionCalled)
        
        let pushPayload = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 300)
        
        service.pushRegistry(pushRegistry,
                             didReceiveIncomingPushWith: pushPayload,
                             for: .voIP) { }
        
        // Advance past the max timeout but below the 300
        await testClock.advance(by: .seconds(100))
        await fulfillment(of: [expectation], timeout: 1)
    }
    
    func testWalletAPIRingEndsWhenTheCallNeverStarts() async {
        setupService()
        
        let pushPayload = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 45)
        pushPayload.dict[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] = nil
        
        let ended = expectation(description: "Call ended")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTAssertEqual(reason, .remoteEnded)
            ended.fulfill()
        }
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pushPayload, for: .voIP) { }
        
        await testClock.advance(by: .seconds(21))
        await fulfillment(of: [ended], timeout: 1)
    }
    
    func testRoomRingsAgainAfterAMissedCall() async {
        setupService()
        
        let missed = expectation(description: "First call ended unanswered")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTAssertEqual(reason, .unanswered)
            missed.fulfill()
        }
        service.pushRegistry(pushRegistry,
                             didReceiveIncomingPushWith: PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30),
                             for: .voIP) { }
        await testClock.advance(by: .seconds(31))
        await fulfillment(of: [missed], timeout: 1)
        
        let ringsAgain = expectation(description: "Second call rings")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("The second call shouldn't have ended: \(reason.rawValue)")
        }
        service.pushRegistry(pushRegistry,
                             didReceiveIncomingPushWith: PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30),
                             for: .voIP) { ringsAgain.fulfill() }
        await fulfillment(of: [ringsAgain], timeout: 1)
    }
    
    // MARK: - Helpers
    
    private func assertPushIsEndedStraightAway(_ pushPayload: PKPushPayload) async {
        let reportsBefore = callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount
        let ended = expectation(description: "Call ended")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTAssertEqual(reason, .failed)
            ended.fulfill()
        }
        let handled = expectation(description: "Push handled")
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pushPayload, for: .voIP) { handled.fulfill() }
        
        await fulfillment(of: [ended, handled], timeout: 1)
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount, reportsBefore + 1)
    }
    
    private func setupService(roomCallType: String? = nil) {
        pushRegistry = PKPushRegistry(queue: nil)
        callProvider = CXProviderMock(.init())
        currentDate = Date()
        testClock = TestClock()
        let dateProvider: () -> Date = {
            self.currentDate
        }
        service = ElementCallService(callProvider: callProvider,
                                     timeProvider: TimeProvider(clock: testClock, now: dateProvider),
                                     roomCallTypeProvider: { _ in roomCallType })
    }
}

private class PKPushPayloadMock: PKPushPayload {
    var dict: [AnyHashable: Any] = [:]
    
    override init() {
        dict[ElementCallServiceNotificationKey.roomID.rawValue] = "!room:example.com"
        dict[ElementCallServiceNotificationKey.roomDisplayName.rawValue] = "welcome"
        dict[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] = "$000"
        dict[ElementCallServiceNotificationKey.expirationDate.rawValue] = Date(timeIntervalSince1970: 10)
    }
    
    override var dictionaryPayload: [AnyHashable: Any] {
        dict
    }
    
    func updatingExpiration(_ from: Date, lifetime: TimeInterval) -> Self {
        dict[ElementCallServiceNotificationKey.expirationDate.rawValue] = from.addingTimeInterval(lifetime)
        return self
    }
}
