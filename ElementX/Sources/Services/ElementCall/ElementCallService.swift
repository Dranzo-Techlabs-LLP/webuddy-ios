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
        didSet { ongoingCallRoomIDSubject.send(ongoingCallID?.roomID) }
    }
    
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
         roomCallTypeProvider: ((String) async -> String?)? = nil) {
        pushRegistry = PKPushRegistry(queue: nil)
        
        self.timeProvider = timeProvider ?? TimeProvider(clock: ContinuousClock(), now: Date.init)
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
        // Only a Matrix ring has an event to decline. The Wallet API's ring is cancelled by the
        // caller leaving the call, which `observeIncomingCall` watches for.
        let rtcNotificationID = dictionary[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] as? String
        // A Date from the NSE; epoch milliseconds from the Wallet API's JSON.
        let expirationDate = (dictionary[ElementCallServiceNotificationKey.expirationDate.rawValue] as? Date)
            ?? (dictionary[ElementCallServiceNotificationKey.expirationDate.rawValue] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let nowDate = timeProvider.now()
        
        // iOS stops delivering VoIP pushes to an app that doesn't report every one of them as a call,
        // so a push that shouldn't ring is still reported, then ended straight away.
        let reasonNotToRing: String? = if let roomID {
            if ongoingCallID?.roomID == roomID {
                "a call is already ongoing in this room"
            } else if let incomingCallID, incomingCallID.roomID == roomID {
                "this room is already ringing"
            } else if expirationDate.map({ nowDate >= $0 }) ?? true {
                "the call has expired"
            } else {
                nil
            }
        } else {
            "the push has no room"
        }
        
        // The Matrix ring of a call the Wallet API already rang for: keep its event, needed to decline.
        if let incomingCallID, incomingCallID.roomID == roomID, incomingCallID.rtcNotificationID == nil, let rtcNotificationID {
            self.incomingCallID = CallID(callKitID: incomingCallID.callKitID, roomID: incomingCallID.roomID, rtcNotificationID: rtcNotificationID)
        }
        
        if let reasonNotToRing {
            MXLog.warning("Not ringing for an incoming call push: \(reasonNotToRing)")
            reportEndedIncomingCall(callerName: roomDisplayName, completion: completion)
            return
        }
        
        guard let roomID, let expirationDate else { return }
        
        let callID = CallID(callKitID: UUID(), roomID: roomID, rtcNotificationID: rtcNotificationID)
        incomingRoomCallStarted = false
        incomingCallID = callID
        
        if rtcNotificationID == nil {
            endAbandonedCallTask = Task { [weak self] in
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
        
        endUnansweredCallTask = Task { [weak self] in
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
        guard let incomingCallID else {
            MXLog.error("Failed answering incoming call, missing incomingCallID")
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
        endAbandonedCallTask?.cancel()
        
        // Clariva: the Wallet API rings as soon as the caller taps, so the call may not exist yet.
        // Joining then would start a second call (and ring the caller) instead of joining theirs.
        let waitsForTheCall = incomingCallID.rtcNotificationID == nil && !incomingRoomCallStarted
        
        // And delay ending the call so that the app has enough time
        // to get deeplinked into. Clariva: half a second is enough, and joins the call sooner.
        let isVideo = incomingCallIsVideo
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Then end the and call rely on `setupCallSession` to create a new one
            provider.reportCall(with: incomingCallID.callKitID, endedAt: nil, reason: .remoteEnded)
            self.endUnansweredCallTask?.cancel()
            
            Task { @MainActor in
                if waitsForTheCall {
                    await self.waitForIncomingRoomCall()
                }
                
                // Clariva: answer a voice call with the camera off (DM voice intent). Unknown → voice.
                CallMediaChoiceStore.shared.setStartWithVideoMuted(!isVideo, for: incomingCallID.roomID)
                self.actionsSubject.send(.startCall(roomID: incomingCallID.roomID))
            }
        }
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
        if let ongoingCallID {
            actionsSubject.send(.endCall(roomID: ongoingCallID.roomID))
        }
        
        if let incomingCallID {
            Task {
                await sendDeclineCallEvent(incomingCallID)
            }
            endUnansweredCallTask?.cancel()
            endAbandonedCallTask?.cancel()
            self.incomingCallID = nil
        }
        
        tearDownCallSession(sendEndCallAction: false)
        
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
    
    /// Reports a call that ends straight away, so that iOS counts a VoIP push as handled.
    private func reportEndedIncomingCall(callerName: String?, completion: @escaping () -> Void) {
        let callKitID = UUID()
        let update = CXCallUpdate()
        update.localizedCallerName = callerName
        callProvider.reportNewIncomingCall(with: callKitID, update: update) { [weak self] _ in
            self?.callProvider.reportCall(with: callKitID, endedAt: nil, reason: .failed)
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
    
    private func sendDeclineCallEvent(_ incomingCallID: CallID) async {
        guard let rtcNotificationID = incomingCallID.rtcNotificationID else {
            MXLog.info("No rtc notification event to decline.")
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
        
        _ = await roomProxy.declineCall(notificationID: rtcNotificationID)
    }
    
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
                reportEndedCall(incomingCallID: incomingCallID, reason: .declinedElsewhere)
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
        callProvider.reportCall(with: incomingCallID.callKitID, endedAt: nil, reason: reason)
        // So that the next call in this room rings again.
        if self.incomingCallID == incomingCallID {
            self.incomingCallID = nil
        }
    }
}
