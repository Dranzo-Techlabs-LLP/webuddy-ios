//
// Copyright 2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial
// Please see LICENSE files in the repository root for full details.
//

import CallKit
import Combine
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
    let applicationDidBecomeActive = PassthroughSubject<Void, Never>()
    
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
        
        await assertPushIsEndedStraightAway(pushPayload, reason: .unanswered)
    }
    
    /// e.g. the Wallet API's ring after the NSE already reported the Matrix ring. Ending a call for it
    /// showed "Call failed" over the ringing call.
    func testSecondPushForTheRingingCallKeepsItRinging() async {
        setupService()
        
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        let ringingCallID = callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid
        
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("No call should end: \(reason.rawValue)")
        }
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount, 2)
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid, ringingCallID)
    }
    
    func testPushWithoutRoomIsStillReported() async {
        setupService()
        
        let pushPayload = PKPushPayloadMock()
        pushPayload.dict[ElementCallServiceNotificationKey.roomID.rawValue] = nil
        
        await assertPushIsEndedStraightAway(pushPayload, reason: .failed)
    }
    
    /// A call screen left over in the room (e.g. one that never connected) turned every later ring in
    /// the room into "Call failed". A new ring ends it, and rings.
    func testRingInTheRoomOfAnOlderCallEndsThatCallAndRings() async {
        setupService()
        await service.setupCallSession(roomID: "!room:example.com", roomDisplayName: "welcome")
        currentDate = currentDate.addingTimeInterval(60)
        
        var actions: [ElementCallServiceAction] = []
        let cancellable = service.actions.sink { actions.append($0) }
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("The new call shouldn't have ended: \(reason.rawValue)")
        }
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        cancellable.cancel()
        
        XCTAssertNil(service.ongoingCallRoomIDPublisher.value)
        XCTAssertTrue(actions.contains { if case .endCall(roomID: "!room:example.com") = $0 { true } else { false } })
    }
    
    /// A copy of the ring that was just answered (e.g. delayed by APNs) mustn't end the call.
    func testLateRingForTheCallJustAnsweredKeepsTheCall() async {
        setupService()
        await service.setupCallSession(roomID: "!room:example.com", roomDisplayName: "welcome")
        currentDate = currentDate.addingTimeInterval(5)
        
        await assertPushIsEndedStraightAway(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30), reason: .answeredElsewhere)
        XCTAssertEqual(service.ongoingCallRoomIDPublisher.value, "!room:example.com")
    }
    
    func testAnsweringWithClarivaOpenJoinsTheCall() async throws {
        setupService(applicationState: .active)
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        
        let joins = expectation(description: "Joins the call")
        let cancellable = service.actions.sink { if case .startCall(roomID: "!room:example.com") = $0 { joins.fulfill() } }
        try answerRingingCall()
        
        await fulfillment(of: [joins], timeout: 2)
        XCTAssertEqual(callProvider.reportCallWithEndedAtReasonReceivedArguments?.reason, .remoteEnded)
        cancellable.cancel()
    }
    
    /// Element Call can't use the microphone in the background, so answering on the Lock Screen keeps
    /// the CallKit call, asks to open Clariva, and joins once it's open.
    func testAnsweringOnTheLockScreenJoinsOnceClarivaIsOpen() async throws {
        setupService(applicationState: .background)
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        
        let joinsEarly = expectation(description: "Joins before Clariva is open")
        joinsEarly.isInverted = true
        var cancellable = service.actions.sink { if case .startCall = $0 { joinsEarly.fulfill() } }
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("The answered call shouldn't end yet: \(reason.rawValue)")
        }
        try answerRingingCall()
        
        await fulfillment(of: [joinsEarly], timeout: 1)
        XCTAssertEqual(callProvider.reportCallWithUpdatedReceivedArguments?.update.localizedCallerName, "welcome · Open Clariva to talk")
        
        callProvider.reportCallWithEndedAtReasonClosure = nil
        let joins = expectation(description: "Joins once Clariva is open")
        cancellable = service.actions.sink { if case .startCall(roomID: "!room:example.com") = $0 { joins.fulfill() } }
        applicationDidBecomeActive.send()

        await fulfillment(of: [joins], timeout: 2)
        cancellable.cancel()
    }

    /// The Wallet API rings first and the Matrix ring follows, adding its event to the call: the
    /// answered call must still be joined once Clariva is open.
    func testCallAnsweredOnTheLockScreenStillJoinsAfterTheMatrixRing() async throws {
        setupService(applicationState: .background)
        await ring(walletAPIRing())
        try answerRingingCall()

        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("No call should end yet: \(reason.rawValue)")
        }
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        callProvider.reportCallWithEndedAtReasonClosure = nil

        let joins = expectation(description: "Joins once Clariva is open")
        let cancellable = service.actions.sink { if case .startCall(roomID: "!room:example.com") = $0 { joins.fulfill() } }
        applicationDidBecomeActive.send()

        await fulfillment(of: [joins], timeout: 2)
        cancellable.cancel()
    }

    /// The caller's hang-up can't be seen once sync stops in the background, so an answered call
    /// that Clariva never opens for ends, and the room rings again afterwards.
    func testCallAnsweredOnTheLockScreenEndsWhenClarivaIsNeverOpened() async throws {
        setupService(applicationState: .background)
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        try answerRingingCall()

        let ended = expectation(description: "Answered call ended")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTAssertEqual(reason, .remoteEnded)
            ended.fulfill()
        }
        await testClock.advance(by: .seconds(61))
        await fulfillment(of: [ended], timeout: 1)

        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTFail("The new call shouldn't have ended: \(reason.rawValue)")
        }
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount, 2)
    }

    /// Like a phone without call waiting: a call from someone else while an answered call waits for
    /// Clariva is missed, and the answered call carries on.
    func testRingFromAnotherRoomWhileAnAnsweredCallWaitsIsMissed() async throws {
        setupService(applicationState: .background)
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        try answerRingingCall()
        let answeredCallID = callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid

        let otherRoomRing = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30)
        otherRoomRing.dict[ElementCallServiceNotificationKey.roomID.rawValue] = "!other:example.com"
        await assertPushIsEndedStraightAway(otherRoomRing, reason: .unanswered)
        XCTAssertNotEqual(callProvider.reportCallWithEndedAtReasonReceivedArguments?.uuid, answeredCallID)

        callProvider.reportCallWithEndedAtReasonClosure = nil
        let joins = expectation(description: "Joins the answered call")
        let cancellable = service.actions.sink { if case .startCall(roomID: "!room:example.com") = $0 { joins.fulfill() } }
        applicationDidBecomeActive.send()
        await fulfillment(of: [joins], timeout: 2)
        cancellable.cancel()
    }

    /// Once CallKit's call is handed to Element Call it's over in CallKit: a late copy of the ring
    /// mustn't report its ID again, which could ring again over the call being joined.
    func testLatePushAfterTheCallIsHandedOverIsEnded() async throws {
        setupService(applicationState: .active)
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        let answeredCallID = callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid

        let joins = expectation(description: "Joins the call")
        let cancellable = service.actions.sink { if case .startCall = $0 { joins.fulfill() } }
        try answerRingingCall()
        await fulfillment(of: [joins], timeout: 2)
        cancellable.cancel()

        await assertPushIsEndedStraightAway(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30), reason: .answeredElsewhere)
        XCTAssertNotEqual(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid, answeredCallID)
    }

    /// A delayed copy of the answered ring (the same Matrix event) arriving well into the call.
    func testLateCopyOfTheAnsweredRingKeepsTheCall() async {
        setupService()
        await ring(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30))
        await service.setupCallSession(roomID: "!room:example.com", roomDisplayName: "welcome")
        currentDate = currentDate.addingTimeInterval(20)

        await assertPushIsEndedStraightAway(PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30), reason: .answeredElsewhere)
        XCTAssertEqual(service.ongoingCallRoomIDPublisher.value, "!room:example.com")
    }

    func testExpiredPushInTheRoomOfTheOngoingCallKeepsTheCall() async {
        setupService()
        await service.setupCallSession(roomID: "!room:example.com", roomDisplayName: "welcome")
        let pushPayload = PKPushPayloadMock().updatingExpiration(currentDate, lifetime: 30)
        currentDate = currentDate.addingTimeInterval(60)

        await assertPushIsEndedStraightAway(pushPayload, reason: .unanswered)
        XCTAssertEqual(service.ongoingCallRoomIDPublisher.value, "!room:example.com")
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
    
    private func walletAPIRing() -> PKPushPayloadMock {
        let pushPayload = PKPushPayloadMock()
        pushPayload.dict[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] = nil
        pushPayload.dict[ElementCallServiceNotificationKey.expirationDate.rawValue] = NSNumber(value: currentDate.addingTimeInterval(45).timeIntervalSince1970 * 1000)
        return pushPayload
    }

    private func ring(_ pushPayload: PKPushPayload) async {
        let reported = expectation(description: "Push reported")
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pushPayload, for: .voIP) { reported.fulfill() }
        await fulfillment(of: [reported], timeout: 1)
    }
    
    private func answerRingingCall() throws {
        let callID = try XCTUnwrap(callProvider.reportNewIncomingCallWithUpdateCompletionReceivedArguments?.uuid)
        service.provider(CXProvider(configuration: CXProviderConfiguration()), perform: CXAnswerCallAction(call: callID))
    }
    
    private func assertPushIsEndedStraightAway(_ pushPayload: PKPushPayload, reason expectedReason: CXCallEndedReason) async {
        let reportsBefore = callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount
        let ended = expectation(description: "Call ended")
        callProvider.reportCallWithEndedAtReasonClosure = { _, _, reason in
            XCTAssertEqual(reason, expectedReason)
            ended.fulfill()
        }
        let handled = expectation(description: "Push handled")
        service.pushRegistry(pushRegistry, didReceiveIncomingPushWith: pushPayload, for: .voIP) { handled.fulfill() }
        
        await fulfillment(of: [ended, handled], timeout: 1)
        XCTAssertEqual(callProvider.reportNewIncomingCallWithUpdateCompletionCallsCount, reportsBefore + 1)
    }
    
    /// The Wallet API's ring comes without its Matrix event, which is looked up to decline the call.
    func testTheDeclinedRingIsThisCallsLatest() {
        let ringDate = Date()
        let previousCall = ElementCallService.ReceivedRing(eventID: "$previous", date: ringDate.addingTimeInterval(-30))
        let thisCall = ElementCallService.ReceivedRing(eventID: "$this", date: ringDate.addingTimeInterval(4))
        
        XCTAssertEqual(ElementCallService.ringEventID(in: [previousCall, thisCall], ringDate: ringDate), "$this")
        // Quickly declined, before the caller's event arrived: keep waiting for it.
        XCTAssertNil(ElementCallService.ringEventID(in: [previousCall], ringDate: ringDate))
        XCTAssertNil(ElementCallService.ringEventID(in: [], ringDate: ringDate))
        
        // The push took a few seconds to arrive.
        let earlierRing = ElementCallService.ReceivedRing(eventID: "$this", date: ringDate.addingTimeInterval(-5))
        XCTAssertEqual(ElementCallService.ringEventID(in: [earlierRing], ringDate: ringDate), "$this")
    }
    
    private func setupService(roomCallType: String? = nil, applicationState: UIApplication.State = .active) {
        pushRegistry = PKPushRegistry(queue: nil)
        callProvider = CXProviderMock(.init())
        currentDate = Date()
        testClock = TestClock()
        let dateProvider: () -> Date = {
            self.currentDate
        }
        service = ElementCallService(callProvider: callProvider,
                                     timeProvider: TimeProvider(clock: testClock, now: dateProvider),
                                     roomCallTypeProvider: { _ in roomCallType },
                                     applicationState: { applicationState },
                                     applicationDidBecomeActive: applicationDidBecomeActive.eraseToAnyPublisher())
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
