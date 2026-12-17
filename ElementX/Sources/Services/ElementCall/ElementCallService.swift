//
// Copyright 2025 Element Creations Ltd.
// Copyright 2024-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import AVFoundation
import CallKit
import Combine
import Foundation
import MatrixRustSDK
import PushKit
import UIKit
import UserNotifications

// Keep this class testable
struct TimeProvider {
    var clock: any Clock<Duration>
    var now: () -> Date
}

class ElementCallService: NSObject, ElementCallServiceProtocol, PKPushRegistryDelegate, CXProviderDelegate {
    private struct CallID: Equatable {
        let callKitID: UUID
        let roomID: String
        let rtcNotificationID: String?
    }
    
    private let pushRegistry: PKPushRegistry
    private let callController = CXCallController()
    private let callProvider: CXProviderProtocol
    private let timeProvider: TimeProvider
    
    private weak var clientProxy: ClientProxyProtocol? {
        didSet {
            // There's a race condition where a call starts when the app has been killed and the
            // observation set in `incomingCallID` occurs *before* the user session is restored.
            // So observe when the client proxy is set to fix this (the method guards for the call).
            Task { await observeIncomingCall() }
        }
    }
    
    private var incomingCallRoomInfoCancellable: AnyCancellable?
    private var incomingCallID: CallID? {
        didSet {
            Task { await observeIncomingCall() }
        }
    }
    
    private var endUnansweredCallTask: Task<Void, Never>?
    /// Clariva: whether the ringing room's call has started. The Wallet API rings as soon as the
    /// caller taps, so a call that never starts means the caller gave up early.
    private var incomingRoomCallStarted = false
    private var endAbandonedCallTask: Task<Void, Never>?
    
    /// Clariva: whether the ringing call (`incomingCallID`) is a video call, as chosen by the caller.
    /// Kept outside `CallID` as updating `incomingCallID` restarts its observation.
    private var incomingCallIsVideo = false
    /// Looks up a room's latest call type ("voice" | "video" | nil) from the Wallet API, bounded to 2 s.
    private let roomCallTypeProvider: (String) async -> String?
    
    private var ongoingCallID: CallID? {
        didSet {
            ongoingCallStartDate = ongoingCallID == nil ? nil : timeProvider.now()
            ongoingCallRoomIDSubject.send(ongoingCallID?.roomID)
        }
    }
    
    /// Clariva: when the ongoing call started, to tell a late copy of its ring from a new call.
    private var ongoingCallStartDate: Date?
    
    /// Clariva: when the incoming call started ringing, to tell its event from an earlier call's.
    private var incomingCallDate: Date?
    
    /// Clariva: the ringing call's caller, to update CallKit's call screen.
    private var incomingCallerName: String?
    
    /// Clariva: a call answered on the Lock Screen or from another app. Element Call runs in a web view,
    /// which can only use the microphone and camera in the foreground: joining from the background
    /// left a call screen that never connected yet counted as ongoing, which then turned every later
    /// ring into "Call failed". So CallKit keeps the call until Clariva is opened (`joinAnsweredCall`).
    private var answeredCallAwaitingForeground: CallID?
    /// Ends an answered call if Clariva isn't opened in time, as the caller's hang-up can't be seen
    /// once sync stops in the background.
    private var endAwaitingForegroundTask: Task<Void, Never>?
    static let awaitingForegroundTimeout: Duration = .seconds(60)
    /// The incoming call while CallKit has it: ringing, or answered and waiting for Clariva. Once
    /// handed to Element Call (`joinAnsweredCall`) or ended, CallKit no longer does.
    private var liveCallKitID: UUID?
    private let applicationState: () -> UIApplication.State
    private var applicationDidBecomeActiveCancellable: AnyCancellable?
    
    let ongoingCallRoomIDSubject = CurrentValueSubject<String?, Never>(nil)
    var ongoingCallRoomIDPublisher: CurrentValuePublisher<String?, Never> {
        ongoingCallRoomIDSubject.asCurrentValuePublisher()
    }
    
    private let actionsSubject: PassthroughSubject<ElementCallServiceAction, Never> = .init()
    var actions: AnyPublisher<ElementCallServiceAction, Never> {
        actionsSubject.eraseToAnyPublisher()
    }
    
    private var declineListenerHandle: TaskHandle?
    
    /// Clariva: this device's PushKit token (hex), registered with the Wallet API for the signed-in
    /// account so that incoming calls ring while Clariva isn't running.
    private var voipToken: String?
    private var registeredVoIPToken: (token: String, userID: String)?
    
    init(callProvider: CXProviderProtocol? = nil,
         timeProvider: TimeProvider? = nil,
         roomCallTypeProvider: ((String) async -> String?)? = nil,
         applicationState: (() -> UIApplication.State)? = nil,
         applicationDidBecomeActive: AnyPublisher<Void, Never>? = nil) {
        pushRegistry = PKPushRegistry(queue: nil)
        
        self.timeProvider = timeProvider ?? TimeProvider(clock: ContinuousClock(), now: Date.init)
        self.applicationState = applicationState ?? { UIApplication.shared.applicationState }
        if let roomCallTypeProvider {
            self.roomCallTypeProvider = roomCallTypeProvider
        } else {
            self.roomCallTypeProvider = { roomID in
                await WalletAPIClient().fetchRoomCallType(roomId: roomID)
            }
        }
        
        if let callProvider {
            self.callProvider = callProvider
        } else {
            let configuration = CXProviderConfiguration()
            configuration.supportsVideo = true
            configuration.includesCallsInRecents = true
            
            if let callKitIcon = UIImage(named: "images/app-logo") {
                configuration.iconTemplateImageData = callKitIcon.pngData()
            }
            
            // https://stackoverflow.com/a/46077628/730924
            configuration.supportedHandleTypes = [.generic]
            
            self.callProvider = CXProvider(configuration: configuration)
        }
        
        super.init()
        
        pushRegistry.delegate = self
        pushRegistry.desiredPushTypes = [.voIP]
        
        self.callProvider.setDelegate(self, queue: nil)
        
        let didBecomeActive = applicationDidBecomeActive ?? NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .map { _ in }
            .eraseToAnyPublisher()
        applicationDidBecomeActiveCancellable = didBecomeActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.joinAnsweredCallAwaitingForeground()
            }
    }
    
    func setClientProxy(_ clientProxy: any ClientProxyProtocol) {
        self.clientProxy = clientProxy
        registerVoIPTokenIfPossible()
    }
    
    func unregisterVoIPToken() async {
        // Also when the registration is still in flight or failed: the server may have the token anyway.
        guard let token = registeredVoIPToken?.token ?? voipToken,
              let userID = registeredVoIPToken?.userID ?? clientProxy?.userID,
              let accessToken = MatrixSessionAccessToken.forUser(userID) else {
            return
        }
        do {
            try await WalletAPIClient().unregisterVoIPToken(token, accessToken: accessToken)
            registeredVoIPToken = nil
        } catch {
            MXLog.warning("Failed unregistering the VoIP token: \(error)")
        }
    }
    
    func setupCallSession(roomID: String, roomDisplayName: String) async {
        // Drop any ongoing calls when starting a new one
        if ongoingCallID != nil {
            tearDownCallSession()
        }
        
        // If this starting from a ring reuse those identifiers
        // Make sure the roomID matches
        let callID = if let incomingCallID, incomingCallID.roomID == roomID {
            incomingCallID
        } else {
            CallID(callKitID: UUID(), roomID: roomID, rtcNotificationID: nil)
        }
        
        incomingCallID = nil
        ongoingCallID = callID
        
        // Don't bother starting another CallKit session as it won't work properly
        // https://developer.apple.com/forums//thread/767949?answerId=812951022#812951022
        
        // let handle = CXHandle(type: .generic, value: roomDisplayName)
        // let startCallAction = CXStartCallAction(call: callID.callKitID, handle: handle)
        // startCallAction.isVideo = true
        
        // do {
        //     try await callController.request(CXTransaction(action: startCallAction))
        // } catch {
        //     MXLog.error("Failed requesting start call action with error: \(error)")
        // }
    }
    
    func tearDownCallSession() {
        tearDownCallSession(sendEndCallAction: true)
    }
    
    func setAudioEnabled(_ enabled: Bool, roomID: String) {
        guard let ongoingCallID else {
            MXLog.error("Failed toggling call microphone, no calls running")
            return
        }
        
        guard ongoingCallID.roomID == roomID else {
            MXLog.error("Failed toggling call microphone, rooms don't match: \(ongoingCallID.roomID) != \(roomID)")
            return
        }
        
        let transaction = CXTransaction(action: CXSetMutedCallAction(call: ongoingCallID.callKitID, muted: !enabled))
        callController.request(transaction) { error in
            if let error {
                MXLog.error("Failed toggling call microphone with error: \(error)")
            }
        }
    }
    
    // MARK: - PKPushRegistryDelegate
    
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        registerVoIPTokenIfPossible()
    }
    
    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        voipToken = nil
        registeredVoIPToken = nil
    }
    
    /// Two sources: the NSE forwarding a Matrix ring (`reportNewIncomingVoIPPushPayload`), and Clariva's
    /// Wallet API ringing this device directly through APNs while the app isn't running.
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        let dictionary = payload.dictionaryPayload
        let roomID = dictionary[ElementCallServiceNotificationKey.roomID.rawValue] as? String
        let roomDisplayName = dictionary[ElementCallServiceNotificationKey.roomDisplayName.rawValue] as? String
        // Only a Matrix ring comes with its event, which is needed to decline. For the Wallet API's
        // ring it's looked up when declining (`findRingEventID`).
        let rtcNotificationID = dictionary[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] as? String
        // A Date from the NSE; epoch milliseconds from the Wallet API's JSON.
        let expirationDate = (dictionary[ElementCallServiceNotificationKey.expirationDate.rawValue] as? Date)
            ?? (dictionary[ElementCallServiceNotificationKey.expirationDate.rawValue] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let nowDate = timeProvider.now()
        
        // iOS stops delivering VoIP pushes to an app that doesn't report every one of them as a call,
        // so a push that shouldn't ring is still reported: either again as the call it's about, or as
        // a call that ends straight away.

        // The Matrix ring of a call the Wallet API already rang for (or the other way round).
        if let incomingCallID, incomingCallID.roomID == roomID {
            // Keep its event, needed to decline.
            if incomingCallID.rtcNotificationID == nil, let rtcNotificationID {
                self.incomingCallID = CallID(callKitID: incomingCallID.callKitID, roomID: incomingCallID.roomID, rtcNotificationID: rtcNotificationID)
            }
            if liveCallKitID == incomingCallID.callKitID {
                // Ringing, or answered and waiting for Clariva: CallKit refuses the UUID as already
                // reported, which counts as reporting the push, and its screen doesn't change.
                MXLog.info("Another push for the ringing call, keeping it.")
                reportCallAgain(incomingCallID.callKitID, completion: completion)
            } else {
                // Answered and handed to Element Call: its CallKit call is over.
                MXLog.info("A late push for the call that was just answered.")
                reportEndedIncomingCall(callerName: roomDisplayName, reason: .answeredElsewhere, completion: completion)
            }
            return
        }

        guard let roomID else {
            MXLog.warning("Not ringing for an incoming call push: the push has no room")
            reportEndedIncomingCall(callerName: roomDisplayName, reason: .failed, completion: completion)
            return
        }
        guard let expirationDate, nowDate < expirationDate else {
            MXLog.warning("Not ringing for an incoming call push: the call has expired")
            reportEndedIncomingCall(callerName: roomDisplayName, reason: .unanswered, completion: completion)
            return
        }

        // Answered on the Lock Screen and waiting for Clariva: like a phone without call waiting.
        if answeredCallAwaitingForeground != nil {
            MXLog.warning("Not ringing for an incoming call push: another call is waiting for Clariva to open")
            reportEndedIncomingCall(callerName: roomDisplayName, reason: .unanswered, completion: completion)
            return
        }

        // A ring in the room of the ongoing call. In a one-to-one call the other person can only ring
        // again after leaving it, so unless it's a copy of the ring that was answered (the same event,
        // or just after the call started), this call is over: close it and ring.
        if let ongoingCallID, ongoingCallID.roomID == roomID {
            let isSameRing = rtcNotificationID != nil && rtcNotificationID == ongoingCallID.rtcNotificationID
            let isRecentCall = ongoingCallStartDate.map { nowDate.timeIntervalSince($0) < Self.lateRingInterval } ?? false
            if isSameRing || isRecentCall {
                MXLog.info("A late push for the ongoing call.")
                reportEndedIncomingCall(callerName: roomDisplayName, reason: .answeredElsewhere, completion: completion)
                return
            }
            MXLog.warning("A new ring in the room of the ongoing call, ending that call.")
            tearDownCallSession(sendEndCallAction: false)
            actionsSubject.send(.endCall(roomID: ongoingCallID.roomID))
        }

        let callID = CallID(callKitID: UUID(), roomID: roomID, rtcNotificationID: rtcNotificationID)
        incomingRoomCallStarted = false
        incomingCallDate = nowDate
        incomingCallerName = roomDisplayName
        liveCallKitID = callID.callKitID
        incomingCallID = callID
        
        if rtcNotificationID == nil {
            endAbandonedCallTask = Task { @MainActor [weak self] in
                try? await self?.timeProvider.clock.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled,
                      let incomingCallID, incomingCallID.callKitID == callID.callKitID,
                      !incomingRoomCallStarted else {
                    return
                }
                MXLog.info("The call never started, the caller hung up before it connected")
                reportEndedCall(incomingCallID: incomingCallID, reason: .remoteEnded)
            }
        }
        
        let ringDuration: Duration = .seconds(min(expirationDate.timeIntervalSince1970 - nowDate.timeIntervalSince1970, 90))
        
        // Clariva (Android a5f032a3bb/f825b91c6d): the NSE resolves the caller's voice/video choice
        // from the Wallet API. When it couldn't, ring as voice (the privacy-safe default: answering
        // keeps the camera off) and upgrade the call below if the record says video.
        let isVideo = payload.dictionaryPayload[ElementCallServiceNotificationKey.isVideo.rawValue] as? Bool
        incomingCallIsVideo = isVideo ?? false
        
        let update = CXCallUpdate()
        update.hasVideo = isVideo ?? false
        update.localizedCallerName = roomDisplayName
        // https://stackoverflow.com/a/41230020/730924
        update.remoteHandle = .init(type: .generic, value: roomID)
        
        callProvider.reportNewIncomingCall(with: callID.callKitID, update: update) { [weak self] error in
            if let error {
                MXLog.error("Failed reporting new incoming call with error: \(error)")
            }
            
            self?.actionsSubject.send(.receivedIncomingCallRequest)
            
            completion()
        }
        
        if isVideo == nil {
            resolveIncomingCallType(callID: callID, roomDisplayName: roomDisplayName)
        }
        
        endUnansweredCallTask = Task { @MainActor [weak self] in
            try? await self?.timeProvider.clock.sleep(for: ringDuration)
            
            guard let self, !Task.isCancelled else {
                return
            }
            
            if let incomingCallID, incomingCallID.callKitID == callID.callKitID {
                reportEndedCall(incomingCallID: incomingCallID, reason: .unanswered)
            }
        }
    }
    
    // MARK: - CXProviderDelegate
    
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MXLog.info("Call provider did activate audio session")
    }
    
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MXLog.info("Call provider did deactivate audio session")
    }
    
    func providerDidReset(_ provider: CXProvider) {
        MXLog.info("Call provider did reset: \(provider)")
    }
    
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let incomingCallID, incomingCallID.callKitID == action.callUUID else {
            MXLog.error("Failed answering incoming call, it isn't the ringing call")
            action.fail()
            return
        }
        
        // Fixes broken videos on EC web when a CallKit session is established.
        //
        // Reporting an ongoing call through `reportNewIncomingCall` + `CXAnswerCallAction`
        // or `reportOutgoingCall:connectedAt:` will give exclusive access for media to the
        // ongoing process, which is different than the WKWebKit is running on, making EC
        // unable to aquire media streams.
        // Reporting the call as ended imediately after answering it works around that
        // as EC gets access to media again and EX builds the right UI in `setupCallSession`
        //
        // https://developer.apple.com/forums//thread/767949?answerId=812951022#812951022
        //
        // https://github.com/element-hq/element-x-ios/issues/3041
        // https://forums.developer.apple.com/forums/thread/685268
        // https://stackoverflow.com/questions/71483732/webrtc-running-from-wkwebview-avaudiosession-development-roadblock
        
        // First fullfill the action
        action.fulfill()
        endUnansweredCallTask?.cancel()
        
        // Clariva: `.inactive` is CallKit's own screen over Clariva, which ending the call dismisses.
        guard applicationState() == .background else {
            joinAnsweredCall(incomingCallID)
            return
        }
        
        MXLog.info("Answered while Clariva is in the background, joining once it's opened.")
        answeredCallAwaitingForeground = incomingCallID
        // CallKit's call screen has a button that opens Clariva: say that it's needed.
        let update = CXCallUpdate()
        update.localizedCallerName = [incomingCallerName, "Open Clariva to talk"].compactMap { $0 }.joined(separator: " · ")
        callProvider.reportCall(with: incomingCallID.callKitID, updated: update)

        // Answering from a banner over another app shows no CallKit screen, only the green pill:
        // a notification to tap, which opens Clariva.
        let content = UNMutableNotificationContent()
        content.title = incomingCallerName ?? "Clariva"
        content.body = "Call answered. Open Clariva to talk."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.openToTalkNotificationID, content: content, trigger: nil))

        let answeredCallKitID = incomingCallID.callKitID
        endAwaitingForegroundTask = Task { @MainActor [weak self] in
            try? await self?.timeProvider.clock.sleep(for: Self.awaitingForegroundTimeout)
            guard let self, !Task.isCancelled,
                  let answeredCallID = self.incomingCallID, answeredCallID.callKitID == answeredCallKitID,
                  answeredCallAwaitingForeground?.callKitID == answeredCallKitID else {
                return
            }
            MXLog.info("Clariva wasn't opened for the answered call, ending it.")
            reportEndedCall(incomingCallID: answeredCallID, reason: .remoteEnded)
        }
    }

    private static let openToTalkNotificationID = "clariva.call.open-to-talk"

    /// Ends the wait for Clariva: removes the notification, and restores the caller's name, which
    /// Phone's Recents keeps.
    private func stopAwaitingForeground(callKitID: UUID) {
        answeredCallAwaitingForeground = nil
        endAwaitingForegroundTask?.cancel()
        endAwaitingForegroundTask = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.openToTalkNotificationID])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.openToTalkNotificationID])

        let update = CXCallUpdate()
        update.localizedCallerName = incomingCallerName
        callProvider.reportCall(with: callKitID, updated: update)
    }

    /// Clariva: hands an answered call from CallKit to Element Call.
    private func joinAnsweredCall(_ answeredCallID: CallID) {
        endAbandonedCallTask?.cancel()

        // The Wallet API rings as soon as the caller taps, so the call may not exist yet.
        // Joining then would start a second call (and ring the caller) instead of joining theirs.
        let waitsForTheCall = answeredCallID.rtcNotificationID == nil && !incomingRoomCallStarted

        // And delay ending the call so that the app has enough time
        // to get deeplinked into. Clariva: half a second is enough, and joins the call sooner.
        let isVideo = incomingCallIsVideo
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Then end the and call rely on `setupCallSession` to create a new one
            if self.liveCallKitID == answeredCallID.callKitID {
                self.liveCallKitID = nil
            }
            self.callProvider.reportCall(with: answeredCallID.callKitID, endedAt: nil, reason: .remoteEnded)

            Task { @MainActor in
                if waitsForTheCall {
                    await self.waitForIncomingRoomCall()
                }

                // Answer a voice call with the camera off (DM voice intent). Unknown → voice.
                CallMediaChoiceStore.shared.setStartWithVideoMuted(!isVideo, for: answeredCallID.roomID)
                self.actionsSubject.send(.startCall(roomID: answeredCallID.roomID))
            }
        }
    }

    private func joinAnsweredCallAwaitingForeground() {
        guard let answeredCallKitID = answeredCallAwaitingForeground?.callKitID else { return }
        stopAwaitingForeground(callKitID: answeredCallKitID)

        // The caller may have hung up meanwhile, which ends the call (`reportEndedCall`). The
        // ringing call's ID may since have gained its Matrix ring event, so compare CallKit's.
        guard let incomingCallID, incomingCallID.callKitID == answeredCallKitID else { return }

        MXLog.info("Clariva is open, joining the answered call.")
        joinAnsweredCall(incomingCallID)
    }
    
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let ongoingCallID {
            actionsSubject.send(.setAudioEnabled(!action.isMuted, roomID: ongoingCallID.roomID))
        } else {
            MXLog.error("Failed muting/unmuting call, missing ongoingCallID")
        }
        
        action.fulfill()
    }
    
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        #if targetEnvironment(simulator)
        // This gets called for no reason on simulators, where CallKit
        // isn't even supported, ignore it.
        #else
        if let ongoingCallID, ongoingCallID.callKitID == action.callUUID {
            actionsSubject.send(.endCall(roomID: ongoingCallID.roomID))
            tearDownCallSession(sendEndCallAction: false)
        }

        // Only the call CallKit ends: with two calls, "End & Accept" ends the other one.
        if let incomingCallID, incomingCallID.callKitID == action.callUUID {
            let ringDate = incomingCallDate ?? timeProvider.now()
            Task {
                await sendDeclineCallEvent(incomingCallID, ringDate: ringDate)
            }
            endUnansweredCallTask?.cancel()
            endAbandonedCallTask?.cancel()
            if answeredCallAwaitingForeground?.callKitID == incomingCallID.callKitID {
                stopAwaitingForeground(callKitID: incomingCallID.callKitID)
            }
            liveCallKitID = nil
            self.incomingCallID = nil
        }

        action.fulfill()
        #endif
    }
    
    // MARK: - Private
    
    /// Waits, at most 10 seconds, for the ringing room's call to start (see `incomingRoomCallStarted`).
    private func waitForIncomingRoomCall() async {
        for _ in 0..<40 where !incomingRoomCallStarted {
            try? await timeProvider.clock.sleep(for: .milliseconds(250))
        }
    }
    
    /// How soon after a call starts a ring in its room is taken for a late copy of the answered ring.
    static let lateRingInterval: TimeInterval = 15
    
    /// Reports a call that ends straight away, so that iOS counts a VoIP push as handled.
    private func reportEndedIncomingCall(callerName: String?, reason: CXCallEndedReason, completion: @escaping () -> Void) {
        let callKitID = UUID()
        let update = CXCallUpdate()
        update.localizedCallerName = callerName
        callProvider.reportNewIncomingCall(with: callKitID, update: update) { [weak self] _ in
            self?.callProvider.reportCall(with: callKitID, endedAt: nil, reason: reason)
            completion()
        }
    }
    
    /// Reports CallKit's live call again for another push about it. CallKit refuses it as already
    /// reported (`callUUIDAlreadyExists`), which still counts as reporting the push, and changes nothing.
    private func reportCallAgain(_ callKitID: UUID, completion: @escaping () -> Void) {
        callProvider.reportNewIncomingCall(with: callKitID, update: CXCallUpdate()) { _ in
            completion()
        }
    }
    
    private func registerVoIPTokenIfPossible() {
        guard let voipToken, let userID = clientProxy?.userID else { return }
        guard registeredVoIPToken?.token != voipToken || registeredVoIPToken?.userID != userID else { return }
        guard let accessToken = MatrixSessionAccessToken.forUser(userID) else {
            MXLog.warning("No access token to register the VoIP token with.")
            return
        }
        
        #if DEBUG
        let environment = "sandbox"
        #else
        let environment = "production"
        #endif
        
        registeredVoIPToken = (voipToken, userID)
        Task { [weak self] in
            do {
                try await WalletAPIClient().registerVoIPToken(voipToken, environment: environment, accessToken: accessToken)
                MXLog.info("Registered the VoIP token for incoming calls.")
            } catch {
                MXLog.error("Failed registering the VoIP token: \(error)")
                self?.registeredVoIPToken = nil
            }
        }
    }
    
    /// Fallback for pushes without the call type (e.g. the NSE lookup failed): the call was reported
    /// as voice, so look the type up again and upgrade the ringing call if it's a video call.
    private func resolveIncomingCallType(callID: CallID, roomDisplayName: String?) {
        Task { [weak self, roomCallTypeProvider] in
            let callType = await roomCallTypeProvider(callID.roomID)
            
            guard callType == "video" else {
                MXLog.info("Incoming call in \(callID.roomID) stays a voice call (type: \(callType ?? "unknown")).")
                return
            }
            
            await self?.upgradeIncomingCallToVideo(callID: callID, roomDisplayName: roomDisplayName)
        }
    }
    
    @MainActor
    private func upgradeIncomingCallToVideo(callID: CallID, roomDisplayName: String?) {
        // The call may have been answered, declined or replaced in the meantime.
        guard let incomingCallID, incomingCallID.callKitID == callID.callKitID else {
            return
        }
        
        MXLog.info("Incoming call in \(callID.roomID) is a video call, updating CallKit.")
        incomingCallIsVideo = true
        
        let update = CXCallUpdate()
        update.hasVideo = true
        update.localizedCallerName = roomDisplayName
        update.remoteHandle = .init(type: .generic, value: callID.roomID)
        callProvider.reportCall(with: callID.callKitID, updated: update)
    }
    
    private func tearDownCallSession(sendEndCallAction: Bool = true) {
        if sendEndCallAction, let ongoingCallID {
            let transaction = CXTransaction(action: CXEndCallAction(call: ongoingCallID.callKitID))
            callController.request(transaction) { error in
                if let error {
                    MXLog.error("Failed transaction with error: \(error)")
                }
            }
        }
        
        ongoingCallID = nil
    }
    
    /// Tells the caller that the call was declined, so that their app stops calling.
    @MainActor
    private func sendDeclineCallEvent(_ incomingCallID: CallID, ringDate: Date) async {
        // Declining on the Lock Screen leaves Clariva in the background, where iOS would suspend it
        // before the caller is told.
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Decline call")
        defer { UIApplication.shared.endBackgroundTask(backgroundTask) }
        
        // A push that launched Clariva rings before the session is restored.
        for _ in 0..<40 where clientProxy == nil {
            try? await timeProvider.clock.sleep(for: .milliseconds(250))
        }
        
        guard let clientProxy else {
            MXLog.warning("A ClientProxy is needed to fetch the room.")
            return
        }
        
        guard case let .joined(roomProxy) = await clientProxy.roomForIdentifier(incomingCallID.roomID) else {
            MXLog.warning("Failed to fetch a joined room for the incoming call.")
            return
        }
        
        var rtcNotificationID = incomingCallID.rtcNotificationID
        if rtcNotificationID == nil {
            rtcNotificationID = await findRingEventID(roomProxy: roomProxy, ringDate: ringDate)
        }
        
        guard let rtcNotificationID else {
            MXLog.warning("No rtc notification event to decline.")
            return
        }
        
        switch await roomProxy.declineCall(notificationID: rtcNotificationID) {
        case .success:
            MXLog.info("Declined the call, rtc notification \(rtcNotificationID).")
        case .failure(let error):
            MXLog.error("Failed declining the call: \(error)")
        }
    }
    
    /// Finds the Matrix event of a call that the Wallet API rang for, whose push doesn't have it.
    ///
    /// The Wallet API rings as soon as the caller taps and their Element Call sends the event a few
    /// seconds later, once it has joined. So a quick decline waits for it, at most 15 seconds.
    @MainActor
    private func findRingEventID(roomProxy: JoinedRoomProxyProtocol, ringDate: Date) async -> String? {
        // Without this the live timeline has no items when the room isn't open.
        await roomProxy.subscribeForUpdates()
        
        for _ in 0..<60 {
            let rings = Self.receivedRings(in: roomProxy.timeline.timelineItemProvider.itemProxies)
            if let eventID = Self.ringEventID(in: rings, ringDate: ringDate) {
                return eventID
            }
            try? await timeProvider.clock.sleep(for: .milliseconds(250))
        }
        return nil
    }
    
    struct ReceivedRing: Equatable {
        let eventID: String
        let date: Date
    }
    
    private static func receivedRings(in items: [TimelineItemProxy]) -> [ReceivedRing] {
        items.compactMap { itemProxy in
            guard case let .event(eventItemProxy) = itemProxy,
                  !eventItemProxy.isOwn,
                  case .rtcNotification = eventItemProxy.content,
                  case let .eventId(eventID) = eventItemProxy.item.eventOrTransactionId else {
                return nil
            }
            return ReceivedRing(eventID: eventID, date: eventItemProxy.timestamp)
        }
    }
    
    /// The latest ring, unless it's from before this call: declining an earlier call's wouldn't reach
    /// the caller. The push may have taken a while or the clocks may differ, hence the leeway.
    static func ringEventID(in rings: [ReceivedRing], ringDate: Date) -> String? {
        rings
            .filter { $0.date > ringDate.addingTimeInterval(-ringDateLeeway) }
            .max { $0.date < $1.date }?
            .eventID
    }
    
    static let ringDateLeeway: TimeInterval = 10
    
    private func observeIncomingCall() async {
        incomingCallRoomInfoCancellable = nil
        
        guard let incomingCallID else {
            MXLog.info("No incoming call to observe for.")
            return
        }
        
        guard let clientProxy else {
            MXLog.warning("A ClientProxy is needed to fetch the room.")
            return
        }
        
        guard case let .joined(roomProxy) = await clientProxy.roomForIdentifier(incomingCallID.roomID) else {
            MXLog.warning("Failed to fetch a joined room for the incoming call.")
            return
        }
        
        roomProxy.subscribeToRoomInfoUpdates()
        
        incomingCallRoomInfoCancellable = roomProxy
            .infoPublisher
            .compactMap { ($0.hasRoomCall, $0.activeRoomCallParticipants) }
            .removeDuplicates { $0 == $1 }
            // The SDK publishes on its own threads; the call state lives on the main one.
            .receive(on: DispatchQueue.main)
            .handleEvents(receiveOutput: { [weak self] hasRoomCall, _ in
                if hasRoomCall { self?.incomingRoomCallStarted = true }
            })
            .drop { hasRoomCall, _ in
                // Filter all updates before hasRoomCall becomes `true`. Then we can correctly
                // detect its change to `false` to stop ringing when the caller hangs up.
                !hasRoomCall
            }
            .sink { [weak self] hasOngoingCall, activeRoomCallParticipants in
                guard let self else { return }
                
                let participants: [String] = activeRoomCallParticipants
                
                if !hasOngoingCall {
                    MXLog.info("Call cancelled by remote")
                    reportEndedCall(incomingCallID: incomingCallID, reason: .remoteEnded)
                } else if participants.contains(roomProxy.ownUserID) {
                    MXLog.info("Call answered elsewhere")
                    reportEndedCall(incomingCallID: incomingCallID, reason: .answeredElsewhere)
                }
            }
        
        guard let rtcNotificationID = incomingCallID.rtcNotificationID else {
            MXLog.warning("Decline: No RTC notification ID found for the incoming call.")
            return
        }
        
        MXLog.info("Observe decline events for notification \(rtcNotificationID)")
        
        let listener: CallDeclineListener = SDKListener { [weak self] senderID in
            guard let self else { return }
            
            MXLog.debug("Call declined event received from \(senderID)")
            
            if senderID == roomProxy.ownUserID {
                // Stop ringing!
                MXLog.debug("Call declined elsewhere")
                Task { @MainActor [weak self] in
                    self?.reportEndedCall(incomingCallID: incomingCallID, reason: .declinedElsewhere)
                }
            }
        }
        
        guard case let .success(handle) = roomProxy.subscribeToCallDeclineEvents(rtcNotificationEventID: rtcNotificationID, listener: listener) else {
            MXLog.error("Unable to listen for decline events.")
            return
        }
        
        declineListenerHandle = handle
    }
    
    private func reportEndedCall(incomingCallID: CallID, reason: CXCallEndedReason) {
        declineListenerHandle?.cancel()
        declineListenerHandle = nil
        endUnansweredCallTask?.cancel()
        endAbandonedCallTask?.cancel()
        // By CallKit's ID: the call's ID may since have gained its Matrix ring event.
        let callKitID = incomingCallID.callKitID
        if answeredCallAwaitingForeground?.callKitID == callKitID {
            stopAwaitingForeground(callKitID: callKitID)
        }
        if liveCallKitID == callKitID {
            liveCallKitID = nil
        }
        callProvider.reportCall(with: callKitID, endedAt: nil, reason: reason)
        // So that the next call in this room rings again.
        if self.incomingCallID?.callKitID == callKitID {
            self.incomingCallID = nil
        }
    }
}
